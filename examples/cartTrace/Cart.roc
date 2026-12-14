## The app's own code: an order and what each action does to it. It imports
## no platform, so the app's host and a model's suite can both use it.
Cart := [].{

	Line : { item : Str, cents : U64 }

	## `Due` holds what is still owed.
	Status : [Open, Due(U64), Paid, Shipped]

	Order : { lines : List(Line), status : Status }

	Action : [Add(Line), Remove(Str), Checkout, Pay(U64), Ship]

	init : Order
	init = { lines: [], status: Open }

	total : Order -> U64
	total = |order| order.lines.fold(0, |sum, line| sum + line.cents)

	## The order after an action. An action that makes no sense in the
	## order's status leaves it as it was.
	update : Order, Action -> Order
	update = |order, action| match (order.status, action) {
		(Open, Add(line)) => { ..order, lines: order.lines.append(line) }
		(Open, Remove(item)) => { ..order, lines: order.lines.drop_if(|line| line.item == item) }
		(Open, Checkout) => if (order.lines.is_empty()) order else { ..order, status: Due(total(order)) }
		(Due(owed), Pay(cents)) => { ..order, status: if (cents >= owed) Paid else Due(owed - cents) }
		(Paid, Ship) => { ..order, status: Shipped }
		_ => order
	}
}

expect Cart.update(Cart.init, Add({ item: "tea", cents: 300 })).lines.len() == 1
expect Cart.update({ lines: [{ item: "tea", cents: 300 }], status: Open }, Checkout).status == Due(300)
expect Cart.update({ lines: [{ item: "tea", cents: 300 }], status: Due(300) }, Ship).status == Due(300)
