## The contacts of an address book, as an import reads them.
Contacts := [].{
	Contact : { name : Str, email : Str }

	## One contact for each email address: the first in the list. Two spellings
	## of an address that differ only in letter case are the same address.
	dedupe : List(Contact) -> List(Contact)
	dedupe = |contacts| {
		var $seen = Set.with_capacity(contacts.len())
		var $kept = List.with_capacity(contacts.len())
		for contact in contacts {
			email = contact.email.with_ascii_lowercased()
			if !$seen.contains(email) {
				$kept = $kept.append(contact)
			}
			$seen = $seen.insert(email)
		}
		$kept
	}
}

expect Contacts.dedupe([
	{ name: "Ada", email: "ada@example.com" },
	{ name: "Grace", email: "grace@example.com" },
	{ name: "Ada Lovelace", email: "Ada@Example.com" },
]).map(|contact| contact.name) == ["Ada", "Grace"]
