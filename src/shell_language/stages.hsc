package shell_language

import runtime from "base:runtime"
import slices from "std:slices"

/*
 * The built-in stages' work that evaluates nothing: sorting and grouping a pipeline's items by a field.
 */

/**
 * Find what an item is sorted or grouped by: a field of it, or itself.
 *
 * @param item The item, of any kind; what's given back shares any list or record in it.
 * @param name The field's name; "" for the item itself.
 * @return The field's value, or the item; Null for an item that isn't a record, or hasn't the field.
 */
key_of :: fn(item : Value, name : string) -> Value {
    if name.count == 0 {
        return item
    }
    match item {
        case Record(record) => return field(record, name) or_else Value.Null
        case _ => return .Null
    }
}

/** What sort_items' comparison is given: the field the items are sorted by, which way, and a key of the sort's kind. */
SortOrder :: struct {
    /** The field's name; "" for the items themselves. */
    field : string,
    /** Whether the largest come first. */
    descending : bool,
    /** The first key of a kind with an order other than null; a key it doesn't compare with sorts after it. */
    sample : Value,
}

/**
 * Tell whether one item goes before another in a sort: by their keys when both are of the sort's kind, and a key of
 * that kind before one that isn't. A strict weak order, so a stable sort keeps equal items, and those not of the
 * kind, in the order they came.
 *
 * @param order The field, the direction and a key of the sort's kind.
 * @param a The item that may go first.
 * @param b The item it may go before.
 * @return true if a's key is of the sort's kind and comes before b's, or b's isn't of that kind; false otherwise.
 */
sorts_before :: fn(order : SortOrder, a : Value, b : Value) -> bool {
    a_key :: key_of(a, order.field)
    b_key :: key_of(b, order.field)
    a_kind :: compare(a_key, order.sample) != null
    b_kind :: compare(b_key, order.sample) != null
    if !a_kind {
        return false
    }
    if !b_kind {
        return true
    }
    difference :: compare(a_key, b_key) or_else 0
    return if order.descending { difference > 0 } else { difference < 0 }
}

/**
 * Sort items in order by a field, or by themselves, as sort does. The sort's kind is that of the first key with an
 * order (an integer, size, duration, instant, text, path or bool); keys of that kind are sorted, and every other key
 * (null, as for an item without the field, a list, a record, or another kind) comes after all of them, in either
 * direction. Equal keys, and those after, stay in the order they came.
 *
 * @param items The items, which aren't changed; the list made shares any list or record in them.
 * @param field The field's name; "" to sort the items by themselves.
 * @param descending Whether the largest come first.
 * @return A new list of them, sorted, on the heap, never freed.
 */
sort_items :: fn(items #escaping : Value[], field : string, descending : bool) -> ptr[mut ValueList] {
    made :: new_list()
    order := SortOrder.{field = field, descending = descending, sample = .Null}
    found := false
    for item in items {
        runtime.array_add(&made.items, item)
        key :: key_of(item, field)
        if !found && compare(key, key) != null && compare(key, Value.Null) == null {
            order.sample = key
            found = true
        }
    }
    if found {
        slices.sort_stable_with(made.items[0..<made.items.count], order, sorts_before)
    }
    return made
}

/**
 * Group items by a field, as group does: a record for each of the field's values, in the order they first come, of
 * the value (named as the field), count, how many, and items, the items with it.
 *
 * Grouped by a field named count or items, the value is named key instead, so the group's own fields don't take its
 * place.
 *
 * @param items The items, which aren't changed; the groups share any list or record in them.
 * @param name The field's name, not empty; an item that isn't a record, or hasn't the field, is grouped under null.
 * @return A new list of the groups, on the heap, never freed; empty for no items.
 */
group_items :: fn(items #escaping : Value[], name #escaping : string) -> ptr[mut ValueList] {
    // Each group's value and items, found by the value; made into records once they're all in
    keys : Value[..]
    defer runtime.array_free(&keys)
    members : ptr[mut ValueList][..]
    defer runtime.array_free(&members)
    for item in items {
        key :: key_of(item, name)
        found := keys.count
        for each, i in keys {
            if found == keys.count && (compare(each, key) or_else 1) == 0 {
                found = i
            }
        }
        // A new value's group is the next, at found
        if found >= keys.count {
            runtime.array_add(&keys, key)
            runtime.array_add(&members, new_list())
        }
        for list, i in members {
            if i == found {
                runtime.array_add(&list.items, item)
            }
        }
    }
    named :: if name == "count" || name == "items" { "key" } else { name }
    made :: new_list()
    for key, i in keys {
        if i >= members.count {
            break
        }
        group :: new_record()
        set_field(group, named, key)
        set_field(group, "count", .Int(cast[i64](members[i].items.count)))
        set_field(group, "items", .List(members[i]))
        runtime.array_add(&made.items, Value.Record(group))
    }
    return made
}
