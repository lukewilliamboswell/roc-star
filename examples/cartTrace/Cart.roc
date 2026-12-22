## A shop's order and what each action of a customer or the warehouse does to
## it. This is the app's own code: it knows nothing of roc-star, and the app
## that made the recording runs this same function.
Cart := [].{

	Line : { item : Str, cents : U64 }

	## `Due` holds what is still owed.
	Status : [Open, Due(U64), Paid, Shipped]

	Order : { lines : List(Line), status : Status }

	Action : [Add(Line), Remove(Str), Checkout, Pay(U64), Ship]

	new : Order
	new = { lines: [], status: Open }

	total : Order -> U64
	total = |order| order.lines.map(|line| line.cents).sum()

	## The order after an action. An action that makes no sense in the
	## order's status leaves the order as it was.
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

expect Cart.update({ lines: [{ item: "tea", cents: 300 }], status: Open }, Checkout).status == Due(300)
expect Cart.update({ lines: [{ item: "tea", cents: 300 }], status: Due(300) }, Pay(300)).status == Paid
expect Cart.update({ lines: [{ item: "tea", cents: 300 }], status: Paid }, Ship).status == Shipped
