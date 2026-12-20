app [target] { star: platform "../../../platform/main.roc" }

import star.Fuzz
import star.Star

policy_name : Star.LoweringMode -> Str
policy_name = |mode| match mode {
	LssSpeed => "lss-speed"
	LssDev => "lss-dev"
	BoxySpeed => "boxy-speed"
	BoxyDev => "boxy-dev"
}

policy_alloc_bytes : Star.LoweringMode -> U64
policy_alloc_bytes = |mode| match mode {
	LssSpeed => 8
	LssDev => 16
	BoxySpeed => 24
	BoxyDev => 32
}

policy_property = Fuzz.target_with!({
	name: "policy-property",
	examples: [Fuzz.example({ name: "default", revision: "1", make: || 1.U8 })],
	generator: Fuzz.u8,
	test!: |_| {
		mode = Star.lowering_policy!()
		label = policy_name(mode)
		count = policy_alloc_bytes(mode)
		_ = Star.measure!(
			"policy:${label}",
			|| {
				buf = List.with_capacity(count).append(1.U8)
				buf.len()
			},
		)
		Star.event!("lowering_policy", label)
		Fuzz.keep
	},
	show: Str.inspect,
})

policy_worker = Fuzz.target_with!({
	name: "policy-worker",
	examples: [Fuzz.example({ name: "worker", revision: "1", make: || 2.U8 })],
	generator: Fuzz.u8,
	test!: |_| {
		mode = Star.lowering_policy!()
		label = policy_name(mode)
		count = policy_alloc_bytes(mode)
		_ = Star.measure!(
			"worker-policy:${label}",
			|| {
				buf = List.with_capacity(count).append(2.U8)
				buf.len()
			},
		)
		Star.event!("worker_policy", label)
		Fuzz.keep
	},
	show: Str.inspect,
})

target = Star.suite([policy_property, policy_worker])

expect {
	policy_name(LssSpeed) == "lss-speed"
		and policy_name(LssDev) == "lss-dev"
		and policy_name(BoxySpeed) == "boxy-speed"
		and policy_name(BoxyDev) == "boxy-dev"
		and policy_alloc_bytes(LssSpeed) == 8
		and policy_alloc_bytes(BoxyDev) == 32
}
