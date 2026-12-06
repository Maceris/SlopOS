package kernel

import intrinsics from "base:intrinsics"
import runtime from "base:runtime"
import concurrency from "std:concurrency"
import arch_interface from "../arch_interface"
import boot_info from "../boot_info"

#if TARGET_ARCH == .x86_64 {
    import arch_x86_64 as arch from "../arch/x86_64"
}
#else_if TARGET_ARCH == .arm64 {
    import arch_aarch64 as arch from "../arch/aarch64"
}
#else_if TARGET_ARCH == .riscv64 {
    import arch_riscv64 as arch from "../arch/riscv64"
}

/*
 * Wired interrupts (roadmap M3, decisions/0039): interrupt controllers the platform service registers,
 * like I/O APICs, and their lines routed to device interrupt IDs on a CPU. The kernel maps a
 * controller's registers, routes and masks its lines, and takes the interrupts, masking a
 * level-triggered line until it's acknowledged.
 *
 * Each CPU has its own device interrupt IDs (arch.device_interrupt_range), each routed from at most
 * one line, recorded in its PerCpu. A route made for an IRQ (irqs.hsc) delivers its interrupts to the
 * IRQ's port binding; a line has at most one IRQ.
 */

/** How many wired interrupt controllers the kernel keeps, registered for good: kernel.controllers' size. */
MAX_CONTROLLERS :: 8
/** Device interrupt IDs a CPU keeps routes for: at least as many as any architecture has. */
MAX_DEVICE_INTERRUPTS :: 256
/** Bytes of registers mapped for each controller: a GICv3 distributor's, which an I/O APIC's 4 KiB fit in. */
CONTROLLER_REGISTERS_SIZE : u64 : 64 * 1024

/** Why a controller couldn't be registered, or a line or message routed. */
InterruptError :: enum {
    /** This architecture doesn't have that kind of controller. */
    UnsupportedKind,
    /** The registers aren't a controller of that kind. */
    NotFound,
    /** MAX_CONTROLLERS controllers are registered already, and none is ever unregistered. */
    TooManyControllers,
    /** No room for the registers in the kernel window, or memory for its page tables. */
    NoMapping,
    /** No controller is registered at that index. */
    NoSuchController,
    /** The controller has no line of that number. */
    NoSuchLine,
    /** No CPU has that index, or it hasn't started. */
    NoSuchCpu,
    /** Every device interrupt ID on that CPU is taken. */
    NoFreeInterrupt,
    /** An IRQ has the line already. */
    LineInUse,
}

/** A wired interrupt controller the kernel has registered: kernel.controllers' entries, never removed. */
WiredController :: struct {
    /** Held while its registers are used (rank Wired), since each one is reached through a select register. */
    lock : concurrency.SpinLock,
    /** The architecture's state for it, set up by arch.init_interrupt_controller. */
    controller : arch.InterruptController,
    /** What kind of controller it is. */
    kind : arch_interface.ControllerKind,
    /** Where its registers are mapped in the kernel window, CONTROLLER_REGISTERS_SIZE bytes of them, uncached. */
    registers : u64,
    /** The physical address of its registers, as it was registered with; how a second registration is known. */
    physical : u64,
    /** How many lines it has, numbered from 0. */
    lines : u32,
    /**
     * The requester ID its interrupts come from, with its segment, as the IOMMU that remaps them sees it
     * (controller_set_source, decisions/0182); meaningful only with has_source.
     */
    source : u32,
    /** Whether source is set, so its lines can be routed through interrupt remapping. */
    has_source : bool,
}

/** Where one of a CPU's device interrupt IDs comes from. */
DeviceRoute :: struct {
    /**
     * ROUTE_FREE, ROUTE_USED or ROUTE_RETIRED; the rest means nothing when it's free. Written under interrupts_lock,
     * atomically, the other fields before it's made ROUTE_USED, and read by the handler without the lock, atomically,
     * before the rest (handle_device_interrupt).
     */
    state : u32,
    /**
     * One past the kernel's epoch when unroute freed it, as retire takes an object's, 0 if it never was: it's routed
     * again only once every CPU has passed a quiescent point since (oldest_quiescent), so a handler that read it as
     * routed is done with it first, as one runs between quiescent points. Under interrupts_lock.
     */
    freed_epoch : u64,
    /**
     * The index of the controller whose line it's routed from; MSI_CONTROLLER for a message-signaled IRQ, and
     * IOMMU_CONTROLLER for an IOMMU's faults.
     */
    controller : u32,
    /** The controller's line, or for a message-signaled interrupt, its event; an IOMMU's number for its faults. */
    line : u32,
    /** How the line triggers: a level-triggered line is masked as each interrupt arrives, until it's acknowledged. */
    trigger : arch_interface.Trigger,
    /** How many interrupts have arrived since it was routed, counted on its CPU without a lock. */
    count : u64,
    /** The Irq object it's for (irqs.hsc), 0 for one the kernel routed for itself. */
    irq : u64,
}

/** A device interrupt ID routed from nothing, free for route_line or route_message. */
ROUTE_FREE : u32 : 0
/** A device interrupt ID routed. */
ROUTE_USED : u32 : 1
/**
 * A device interrupt ID an IRQ was moved off (move_msi_irq): what was on its way there before its message or remapped
 * entry changed goes on to the IRQ, rather than being lost, until the IRQ moves again or is destroyed, which frees it.
 */
ROUTE_RETIRED : u32 : 2

/**
 * Map a controller's registers and set it up with every line masked, so its lines can be routed.
 *
 * kind and registers come from the firmware tables, through the platform service, or from arch.test_device for
 * test_ioapic. Registering one already registered, the same kind at the same address, gives its index again and
 * changes nothing. A controller is registered for good. Takes interrupts_lock.
 *
 * @param kernel The kernel, whose controllers it joins.
 * @param kind What kind of controller it is; the architecture supports only some kinds.
 * @param registers The physical address of its registers, which needn't be page aligned;
 *     CONTROLLER_REGISTERS_SIZE bytes from it are mapped, uncached.
 * @return Its index in kernel.controllers, below MAX_CONTROLLERS, for routing its lines.
 * @error NoMapping The registers couldn't be mapped into the kernel window.
 * @error UnsupportedKind This architecture doesn't have that kind of controller; the registers are unmapped again.
 * @error NotFound The registers aren't a controller of that kind; they're unmapped again.
 * @error TooManyControllers MAX_CONTROLLERS are registered already; the registers are unmapped again.
 */
register_controller :: fn(
    kernel : ptr[mut Kernel],
    kind : arch_interface.ControllerKind,
    registers : boot_info.PhysicalAddress
) -> Result[u32, InterruptError] {
    // Registered already: the same one
    for index in 0..<cast[usize](intrinsics.atomic_load_u32_acquire(&kernel.controller_count)) {
        if index < MAX_CONTROLLERS
            && kernel.controllers[index].physical == cast[u64](registers)
            && kernel.controllers[index].kind == kind {
            return .Ok(cast[u32](index))
        }
    }
    mapped := cast[u64](0)
    match map_device(kernel, registers, CONTROLLER_REGISTERS_SIZE) {
        case Ok(address) => mapped = address
        case Error(error) => return .Error(.NoMapping)
    }
    controller : arch.InterruptController
    lines := cast[u32](0)
    match arch.init_interrupt_controller(&controller, kind, cast[arch_interface.VirtualAddress](mapped)) {
        case Ok(count) => lines = count
        case Error(error) => {
            unmap_device(kernel, mapped, CONTROLLER_REGISTERS_SIZE)
            return .Error(
                if error == .UnsupportedKind { InterruptError.UnsupportedKind } else { InterruptError.NotFound }
            )
        }
    }
    lock_at(&kernel.interrupts_lock, .Interrupts)
    index :: kernel.controller_count
    if cast[usize](index) >= MAX_CONTROLLERS {
        unlock_at(&kernel.interrupts_lock, .Interrupts)
        unmap_device(kernel, mapped, CONTROLLER_REGISTERS_SIZE)
        return .Error(.TooManyControllers)
    }
    kernel.controllers[index] = WiredController.{
        controller = controller,
        kind = kind,
        registers = mapped,
        physical = cast[u64](registers),
        lines = lines,
    }
    intrinsics.atomic_store_u32_release(&kernel.controller_count, index + 1)
    unlock_at(&kernel.interrupts_lock, .Interrupts)
    return .Ok(index)
}

/**
 * Route a controller's line to a free device interrupt ID on a CPU, leaving the line masked.
 *
 * The route is recorded in the CPU's device_routes under interrupts_lock, then the controller is programmed under its
 * own lock. Nothing checks that the line isn't routed already, unless it's for an IRQ.
 *
 * @param kernel The kernel, whose per_cpus' routes change under interrupts_lock; the controller is programmed
 *     under its own lock after. The caller holds no lock of rank Interrupts or above.
 * @param controller_index The controller's index, from register_controller.
 * @param line The controller's line, below its count of lines.
 * @param cpu_index The index of the CPU its interrupts go to, which has to have started.
 * @param trigger How the line triggers; a level-triggered line is masked as each interrupt arrives.
 * @param polarity Whether the line is active high or low, as the firmware tables say.
 * @param irq The Irq object (irqs.hsc) the route delivers to, as its address, or 0 for a route the kernel keeps for
 *     itself, like test_ioapic's. A line has at most one IRQ.
 * @return The device interrupt ID the line now raises on that CPU, in arch.device_interrupt_range.
 * @error NoSuchController No controller is registered at controller_index.
 * @error NoSuchLine The controller has no such line.
 * @error NoSuchCpu No started CPU has that index.
 * @error LineInUse irq isn't 0, and an IRQ has the line already, on any CPU.
 * @error NoFreeInterrupt Every device interrupt ID on that CPU is routed.
 */
route_line :: fn(
    kernel : ptr[mut Kernel],
    controller_index : u32,
    line : u32,
    cpu_index : u32,
    trigger : arch_interface.Trigger,
    polarity : arch_interface.Polarity,
    irq : u64 = 0
) -> Result[arch_interface.InterruptId, InterruptError] {
    wired :: controller_at(kernel, controller_index) or_return .Error(.NoSuchController)
    if line >= wired.lines {
        return .Error(.NoSuchLine)
    }
    cpus :: kernel.cpus
    per_cpus :: kernel.per_cpus
    if cast[usize](cpu_index) >= cpus.count || cast[usize](cpu_index) >= per_cpus.count || per_cpus[cpu_index] == 0 {
        return .Error(.NoSuchCpu)
    }
    cpu :: cast[ptr[mut PerCpu]](per_cpus[cpu_index])
    first, count :: arch.device_interrupt_range()
    runtime.assert(
        cast[usize](count) <= MAX_DEVICE_INTERRUPTS,
        "MAX_DEVICE_INTERRUPTS covers every architecture's device interrupt IDs"
    )
    slot : usize = MAX_DEVICE_INTERRUPTS
    lock_at(&kernel.interrupts_lock, .Interrupts)
    // A line an IRQ has is routed for nothing else
    if irq != 0 && line_has_irq(kernel, controller_index, line) {
        unlock_at(&kernel.interrupts_lock, .Interrupts)
        return .Error(.LineInUse)
    }
    oldest :: oldest_quiescent(kernel)
    for i in 0..<cast[usize](count) {
        if reusable(&cpu.device_routes[i], oldest) {
            slot = i
            break
        }
    }
    if slot < MAX_DEVICE_INTERRUPTS {
        cpu.device_routes[slot] = DeviceRoute.{
            state = ROUTE_FREE,
            freed_epoch = 0,
            controller = controller_index,
            line = line,
            trigger = trigger,
            count = 0,
            irq = irq,
        }
        intrinsics.atomic_store_u32(&cpu.device_routes[slot].state, ROUTE_USED)
    }
    unlock_at(&kernel.interrupts_lock, .Interrupts)
    if slot == MAX_DEVICE_INTERRUPTS {
        return .Error(.NoFreeInterrupt)
    }
    id :: cast[arch_interface.InterruptId](cast[u32](first) + cast[u32](slot))
    lock_at(&wired.lock, .Wired)
    arch.route_wired(&wired.controller, line, cpus[cpu_index].hardware_id, id, trigger, polarity)
    unlock_at(&wired.lock, .Wired)
    return .Ok(id)
}

/** A route's controller for a message-signaled interrupt, which comes from no controller's line (devices.hsc). */
MSI_CONTROLLER : u32 : 0xffffffff

/**
 * Take a free device interrupt ID on a CPU for a message-signaled interrupt, edge-triggered.
 *
 * Only the CPU's route is recorded, under interrupts_lock; the caller has the device or the IOMMU send the message
 * that raises the ID (arch.route_msi).
 *
 * @param kernel The kernel, whose per_cpus' routes change under interrupts_lock, so the caller holds no lock of
 *     rank Interrupts or above.
 * @param cpu_index The index of the CPU the interrupt goes to, which has to have started.
 * @param event The interrupt's event, its number among its device's, recorded as the route's line; for an IOMMU's
 *     faults, the IOMMU's number.
 * @param irq The message-signaled Irq object it's for, as its address, or 0 for one the kernel routes for itself.
 * @param controller What the route says it comes from: MSI_CONTROLLER for an IRQ's message, IOMMU_CONTROLLER for an
 *     IOMMU's faults.
 * @return The device interrupt ID routed, in arch.device_interrupt_range.
 * @error NoSuchCpu No started CPU has that index.
 * @error NoFreeInterrupt Every device interrupt ID on that CPU is routed.
 */
route_message :: fn(
    kernel : ptr[mut Kernel],
    cpu_index : u32,
    event : u32,
    irq : u64,
    controller : u32 = MSI_CONTROLLER
) -> Result[arch_interface.InterruptId, InterruptError] {
    per_cpus :: kernel.per_cpus
    if cast[usize](cpu_index) >= kernel.cpus.count
        || cast[usize](cpu_index) >= per_cpus.count
        || per_cpus[cpu_index] == 0 {
        return .Error(.NoSuchCpu)
    }
    cpu :: cast[ptr[mut PerCpu]](per_cpus[cpu_index])
    first, count :: arch.device_interrupt_range()
    runtime.assert(
        cast[usize](count) <= MAX_DEVICE_INTERRUPTS,
        "MAX_DEVICE_INTERRUPTS covers every architecture's device interrupt IDs"
    )
    slot : usize = MAX_DEVICE_INTERRUPTS
    lock_at(&kernel.interrupts_lock, .Interrupts)
    oldest :: oldest_quiescent(kernel)
    for i in 0..<cast[usize](count) {
        if reusable(&cpu.device_routes[i], oldest) {
            slot = i
            break
        }
    }
    if slot < MAX_DEVICE_INTERRUPTS {
        cpu.device_routes[slot] = DeviceRoute.{
            state = ROUTE_FREE,
            freed_epoch = 0,
            controller = controller,
            line = event,
            trigger = .Edge,
            count = 0,
            irq = irq,
        }
        intrinsics.atomic_store_u32(&cpu.device_routes[slot].state, ROUTE_USED)
    }
    unlock_at(&kernel.interrupts_lock, .Interrupts)
    if slot == MAX_DEVICE_INTERRUPTS {
        return .Error(.NoFreeInterrupt)
    }
    return .Ok(cast[arch_interface.InterruptId](cast[u32](first) + cast[u32](slot)))
}

/**
 * Mask a controller's line, so it raises nothing until it's unmasked. Takes the controller's lock.
 *
 * @param kernel The kernel, whose controllers are read; the controller's lock (rank Wired) is taken. Safe in
 *     interrupt context, as handle_device_interrupt masks a level-triggered line.
 * @param controller_index The controller's index; one not registered, like MSI_CONTROLLER, is ignored.
 * @param line One of the controller's lines; another stops the kernel.
 */
mask_line :: fn(kernel : ptr[mut Kernel], controller_index : u32, line : u32) {
    wired :: controller_at(kernel, controller_index) or_return void
    runtime.assert(line < wired.lines, "mask_line takes one of the controller's lines")
    lock_at(&wired.lock, .Wired)
    arch.mask_wired(&wired.controller, line)
    unlock_at(&wired.lock, .Wired)
}

/**
 * Unmask a controller's line, so its interrupts arrive at the ID it's routed to. Takes the controller's lock.
 *
 * @param kernel The kernel, whose controllers are read; the controller's lock (rank Wired) is taken.
 * @param controller_index The controller's index; one not registered, like MSI_CONTROLLER, is ignored.
 * @param line One of the controller's lines; another stops the kernel.
 */
unmask_line :: fn(kernel : ptr[mut Kernel], controller_index : u32, line : u32) {
    wired :: controller_at(kernel, controller_index) or_return void
    runtime.assert(line < wired.lines, "unmask_line takes one of the controller's lines")
    lock_at(&wired.lock, .Wired)
    arch.unmask_wired(&wired.controller, line)
    unlock_at(&wired.lock, .Wired)
}

/**
 * Tell whether an IRQ has a controller's line, on any CPU.
 *
 * @param kernel The kernel, whose interrupts_lock the caller holds.
 * @param controller_index Which wired interrupt controller, by its index among the kernel's; only compared with the
 *     routes', so one out of range gives false.
 * @param line The line on that controller, compared with the routes' the same way, unchecked.
 * @return True if a route for an IRQ (not one the kernel keeps for itself) has the line.
 */
line_has_irq :: fn(kernel : ptr[Kernel], controller_index : u32, line : u32) -> bool {
    for address in kernel.per_cpus {
        if address != 0 {
            routes :: &cast[ptr[PerCpu]](address).device_routes
            for route in routes^ {
                if route.state == ROUTE_USED
                    && route.irq != 0
                    && route.controller == controller_index
                    && route.line == line {
                    return true
                }
            }
        }
    }
    return false
}

/**
 * Forget a route, an IRQ's being destroyed or moved twice, so its device interrupt ID is free again once every CPU
 * has passed a quiescent point (DeviceRoute.freed_epoch). Takes interrupts_lock. A handler that read the route before
 * may still deliver to its IRQ, which stays in limbo until then too, its binding gone if it's destroyed.
 *
 * The controller isn't touched: the caller masks the line, or stops the message, first.
 *
 * @param kernel The kernel, whose per_cpus' routes change under interrupts_lock, so the caller holds no lock of
 *     rank Interrupts or above.
 * @param cpu_index The index of the CPU the route is on; one with no started CPU is ignored.
 * @param slot The route's index in that CPU's device_routes, its ID less the range's first; MAX_DEVICE_INTERRUPTS
 *     or more, as an IRQ never routed has, is ignored.
 */
unroute :: fn(kernel : ptr[mut Kernel], cpu_index : u32, slot : u32) {
    per_cpus :: kernel.per_cpus
    if cast[usize](cpu_index) >= per_cpus.count
        || per_cpus[cpu_index] == 0
        || cast[usize](slot) >= MAX_DEVICE_INTERRUPTS {
        return void
    }
    cpu :: cast[ptr[mut PerCpu]](per_cpus[cpu_index])
    lock_at(&kernel.interrupts_lock, .Interrupts)
    cpu.device_routes[slot].freed_epoch = intrinsics.interlocked_increment_u64(&kernel.epoch) + 1
    intrinsics.atomic_store_u32(&cpu.device_routes[slot].state, ROUTE_FREE)
    unlock_at(&kernel.interrupts_lock, .Interrupts)
}

/**
 * Tell whether a route's slot can be routed again: it's free, and was never routed or freed before every CPU's last
 * quiescent point.
 *
 * @param route The slot, under interrupts_lock, which the caller holds.
 * @param oldest oldest_quiescent's epoch.
 * @return True if a new route may go there.
 */
reusable :: fn(route : ptr[DeviceRoute], oldest : u64) -> bool {
    return intrinsics.atomic_load_u32(&route.state) == ROUTE_FREE
        && (route.freed_epoch == 0 || route.freed_epoch - 1 < oldest)
}

/**
 * Retire a route an IRQ is being moved off (ROUTE_RETIRED): what arrives at it still goes to the IRQ, and its ID isn't
 * routed again until unroute frees it. Takes interrupts_lock.
 *
 * @param kernel The kernel, whose per_cpus' routes change under interrupts_lock, so the caller holds no lock of
 *     rank Interrupts or above.
 * @param cpu_index The index of the CPU the route is on; one with no started CPU is ignored.
 * @param slot The route's index in that CPU's device_routes; MAX_DEVICE_INTERRUPTS or more is ignored.
 */
retire_route :: fn(kernel : ptr[mut Kernel], cpu_index : u32, slot : u32) {
    per_cpus :: kernel.per_cpus
    if cast[usize](cpu_index) >= per_cpus.count
        || per_cpus[cpu_index] == 0
        || cast[usize](slot) >= MAX_DEVICE_INTERRUPTS {
        return void
    }
    cpu :: cast[ptr[mut PerCpu]](per_cpus[cpu_index])
    lock_at(&kernel.interrupts_lock, .Interrupts)
    intrinsics.atomic_store_u32(&cpu.device_routes[slot].state, ROUTE_RETIRED)
    unlock_at(&kernel.interrupts_lock, .Interrupts)
}

/**
 * Find a registered controller.
 *
 * @param kernel The kernel, whose controller_count is loaded with acquire; no lock is taken.
 * @param index The controller's index, from register_controller.
 * @return The controller, which stays registered and where it is for good; null if none is registered at index.
 */
controller_at :: fn(kernel : ptr[mut Kernel], index : u32) -> ptr[mut WiredController]? {
    if index >= intrinsics.atomic_load_u32_acquire(&kernel.controller_count) || cast[usize](index) >= MAX_CONTROLLERS {
        return null
    }
    return &kernel.controllers[index]
}

/**
 * Handle a device interrupt on this CPU, from idle or user mode, with interrupts disabled.
 *
 * The route's count goes up; a level-triggered line is masked until it's acknowledged (irq_ack); the interrupt is
 * acknowledged to the local controller either way. Then an IRQ's binding gets a packet, or an IOMMU's faults are
 * read; an IRQ's retired route still gives it the packet. An ID routed from nothing is logged and acknowledged.
 *
 * The route's state is read first, atomically, the rest after it: a route freed meanwhile isn't routed again until
 * this CPU passes a quiescent point, after this returns (DeviceRoute.freed_epoch).
 *
 * @param id The device interrupt ID that arrived, which should be in arch.device_interrupt_range.
 */
handle_device_interrupt :: fn(id : arch_interface.InterruptId) {
    cpu :: per_cpu()
    kernel :: cpu.kernel
    first, count :: arch.device_interrupt_range()
    slot :: cast[usize](cast[u32](id) - cast[u32](first))
    if cast[u32](id) < cast[u32](first) || slot >= cast[usize](count) || slot >= MAX_DEVICE_INTERRUPTS {
        runtime.log_warn("device interrupt % arrived, outside the device interrupts", cast[u32](id))
        arch.end_of_interrupt(id)
        return void
    }
    route :: &cpu.device_routes[slot]
    if intrinsics.atomic_load_u32(&route.state) == ROUTE_FREE {
        runtime.log_warn("device interrupt % arrived, routed from nothing", cast[u32](id))
        arch.end_of_interrupt(id)
        return void
    }
    if route.trigger == .Level {
        mask_line(kernel, route.controller, route.line)
    }
    route.count += 1
    arch.end_of_interrupt(id)
    // An IRQ's: a packet for its driver
    if route.irq != 0 {
        deliver_irq(kernel, cast[ptr[mut Irq]](route.irq))
    }
    else if route.controller == IOMMU_CONTROLLER {
        handle_dma_faults(kernel, route.line)
    }
    if kernel.options.test_ioapic {
        test_device_interrupt(kernel, route)
    }
}
