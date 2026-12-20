app [target] { star: platform "../../../platform/main.roc" }

import star.Fuzz
import star.Star

grow_and_drop! : U8 => U64
grow_and_drop! = |seed_byte| {
	list = List.with_capacity(1).append(seed_byte)
	initial_capacity = list.capacity()
	grown_once = list.reserve(initial_capacity)
	first_capacity = grown_once.capacity()
	grown_twice = grown_once.reserve(first_capacity)
	if first_capacity <= initial_capacity or grown_twice.capacity() <= first_capacity {
		crash "reserve did not grow the list"
	}
	grown_twice.len()
}

test! : List(U8) => U8
test! = |input| {
	seed_byte = input.len().to_u8_wrap()
	before_counters = Star.counters!()
	before_fresh = Star.fresh_alloc_count!()
	before_alloc = Star.alloc_count!()
	before_realloc = Star.realloc_count!()
	before_dealloc = Star.dealloc_count!()
	before_bytes = Star.requested_bytes!()

	length = Star.check_no_leaks!(|| grow_and_drop!(seed_byte))

	after_counters = Star.counters!()
	after_fresh = Star.fresh_alloc_count!()
	after_alloc = Star.alloc_count!()
	after_realloc = Star.realloc_count!()
	after_dealloc = Star.dealloc_count!()
	after_bytes = Star.requested_bytes!()

	if length != 1 {
		crash "unexpected grown list length"
	}

	delta_fresh = after_fresh - before_fresh
	delta_alloc = after_alloc - before_alloc
	delta_realloc = after_realloc - before_realloc
	delta_dealloc = after_dealloc - before_dealloc
	delta_bytes = after_bytes - before_bytes

	delta_counter_allocs = after_counters.allocs - before_counters.allocs
	delta_counter_reallocs = after_counters.reallocs - before_counters.reallocs
	delta_counter_deallocs = after_counters.deallocs - before_counters.deallocs
	delta_counter_bytes = after_counters.requested_bytes - before_counters.requested_bytes

	if delta_counter_allocs != delta_fresh or delta_counter_allocs != 1 {
		crash "fresh allocation count mismatch: counters=${delta_counter_allocs.to_str()}, fresh=${delta_fresh.to_str()}"
	}
	if delta_counter_reallocs != delta_realloc or delta_counter_reallocs < 2 {
		crash "realloc count mismatch: counters=${delta_counter_reallocs.to_str()}, realloc=${delta_realloc.to_str()}"
	}
	if delta_counter_allocs + delta_counter_reallocs != delta_alloc {
		crash "allocs + reallocs (${(delta_counter_allocs + delta_counter_reallocs).to_str()}) != alloc_count! (${delta_alloc.to_str()})"
	}
	if delta_counter_deallocs != delta_dealloc or delta_counter_deallocs != 1 {
		crash "dealloc count mismatch"
	}
	if delta_counter_bytes != delta_bytes or delta_counter_bytes == 0 {
		crash "requested bytes mismatch"
	}
	if after_counters.live_allocs != before_counters.live_allocs {
		crash "live_allocs changed across check_no_leaks!"
	}
	0
}

target = Fuzz.from_bytes!({
	name: "star-counters",
	examples: [Fuzz.example({ name: "seed", revision: "1", make: || [1.U8, 2, 3] })],
	test!,
})
