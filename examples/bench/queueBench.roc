app [target] { fuzz: platform "../../platform/main.roc" }

# The two-list queue of examples/queueModel.roc, with its model target and
# two workloads in one suite.
#
#     roc build --debug examples/bench/queueBench.roc --output=queue-bench
#     ./queue-bench bench
#     ./queue-bench --target=queue check

import fuzz.Bench
import fuzz.Fuzz
import fuzz.Star
import fuzz.Model

Queue : { front : List(U8), back : List(U8) }

push : Queue, U8 -> Queue
push = |queue, item| { ..queue, back: [item].concat(queue.back) }

pop : Queue -> (Try(U8, [Empty]), Queue)
pop = |queue| match queue.front {
	[first, .. as rest] => (Ok(first), { ..queue, front: rest })
	[] => if (queue.back.is_empty()) (Err(Empty), queue) else pop({ front: turned(queue.back), back: [] })
}

turned : List(U8) -> List(U8)
turned = |items| items.fold([], |out, item| [item].concat(out))

World : { queue : Queue, items : List(U8) }

machine : Model.Machine(World, [Push(U8), Pop])
machine = {
	init: { queue: { front: [], back: [] }, items: [] },
	actions: |world| if (world.items.len() < 3) [Push(1), Push(2), Pop] else [Pop],
	step: |world, action| match action {
		Push(item) => { queue: push(world.queue, item), items: world.items.append(item) }
		Pop => { queue: pop(world.queue).1, items: world.items.drop_first(1) }
	},
	rules: [
		Model.always("the queue holds its items in order", |world| world.queue.front.concat(turned(world.queue.back)) == world.items),
	],
}

tour : List([Push(U8), Pop])
tour = [Push(1), Push(2), Push(1), Pop, Pop, Pop, Pop]

## Push `n` items, then pop until empty; returns how many came out.
fill_and_drain : U64 -> U64
fill_and_drain = |n| {
	var $queue = { front: [], back: [] }
	var $i = 0
	while $i < n {
		$queue = push($queue, U64.to_u8_wrap($i))
		$i = $i + 1
	}
	var $popped = 0
	var $done = Bool.False
	while !$done {
		(item, rest) = pop($queue)
		$queue = rest
		match item {
			Ok(_) => {
				$popped = $popped + 1
			}
			Err(Empty) => {
				$done = Bool.True
			}
		}
	}
	$popped
}

## Keep `n` items queued and push one, pop one, `n` times: a steady state.
steady : Queue, U64 -> U64
steady = |start, n| {
	var $queue = start
	var $i = 0
	var $sum = 0
	while $i < n {
		$queue = push($queue, 7)
		(item, rest) = pop($queue)
		$queue = rest
		$sum = $sum + (item ?? 0).to_u64()
		$i = $i + 1
	}
	$sum
}

prefilled : U64 -> Queue
prefilled = |n| {
	var $queue = { front: [], back: [] }
	var $i = 0
	while $i < n {
		$queue = push($queue, 1)
		$i = $i + 1
	}
	$queue
}

target = Star.suite([
	Model.walk_target({ name: "queue", machine, examples: [Model.walk_example(machine, { name: "every goal", revision: "1", trace: tour })] }),
	Bench.workload({
		name: "fill then drain",
		sizes: [250, 500, 1000, 2000, 4000, 8000],
		setup: |n| n,
		run: |n| fill_and_drain(n),
	}),
	Bench.workload({
		name: "steady state",
		sizes: [250, 500, 1000, 2000, 4000, 8000],
		setup: |n| { queue: prefilled(n), n },
		run: |input| steady(input.queue, input.n),
	}),
])
