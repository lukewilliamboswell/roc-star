import Integrity
import Script
import Version

## Pure parts of `scripts/check_glue.roc`: which compiler is running, and
## where that compiler's glue specification is published.
Glue := [].{

	release_tag = |banner|
		match Str.split_on(Script.trim(banner), " ") {
			["Roc", "compiler", "version", tag] if Version.compiler(tag) => Ok(tag)
			_ => Err(UnknownCompiler)
		}

	repository = |tag| if Version.semantic(tag) {
		"roc-lang/roc"
	} else {
		"roc-lang/nightlies"
	}
	source_directory = |tag| if Version.semantic(tag) {
		"roc-source-${tag}"
	} else {
		"roc_nightly-source-${Str.replace_each(tag, "nightly-", "")}"
	}
	source_asset = |tag| "${Glue.source_directory(tag)}.tar.gz"
	source_url = |tag| "https://github.com/${Glue.repository(tag)}/releases/download/${tag}/${Glue.source_asset(tag)}"

	## The lowercase hexadecimal SHA-256 in a release asset digest, which
	## GitHub writes as `sha256:<hex>`.
	sha256_of_digest = |digest| {
		text = Script.trim(digest)
		hex = Str.from_utf8_lossy(text.to_utf8().drop_first(7))
		if Script.starts_with(text, "sha256:") and Integrity.is_hex(hex, 64) {
			Ok(hex)
		} else {
			Err(NotSha256)
		}
	}
}

## Read the release tag from the pinned compiler banner.
expect Glue.release_tag("Roc compiler version 0.1.0\n") == Ok("0.1.0")

## Numbered releases publish their sources alongside the compiler binaries.
expect Glue.source_url("0.1.0") == "https://github.com/roc-lang/roc/releases/download/0.1.0/roc-source-0.1.0.tar.gz"

## Compatibility runs can still identify a dated nightly.
expect Glue.release_tag("Roc compiler version nightly-2026-10-09-258ab27\n") == Ok("nightly-2026-10-09-258ab27")

## release_tag rejects debug compiler banners.
expect Glue.release_tag("Roc compiler version debug-b759efd1") == Err(UnknownCompiler)

## release_tag rejects a bare label without a compiler banner.
expect Glue.release_tag("nightly-build") == Err(UnknownCompiler)

## source_asset formats the nightly source archive filename.
expect Glue.source_asset("nightly-2026-10-09-258ab27") == "roc_nightly-source-2026-10-09-258ab27.tar.gz"

## source_url formats the GitHub nightly release download URL.
expect Glue.source_url("nightly-2026-10-09-258ab27") == "https://github.com/roc-lang/nightlies/releases/download/nightly-2026-10-09-258ab27/roc_nightly-source-2026-10-09-258ab27.tar.gz"

## sha256_of_digest strips the sha256 prefix from a 64-char hex digest.
expect Glue.sha256_of_digest("sha256:a3407158152293bd1bf7183655374502d8da5f06192aa930ed8d240a979d2679\n") == Ok("a3407158152293bd1bf7183655374502d8da5f06192aa930ed8d240a979d2679")

## sha256_of_digest rejects non-sha256 digests.
expect Glue.sha256_of_digest("sha512:a3") == Err(NotSha256)
