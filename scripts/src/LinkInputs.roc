import cli.Env
import cli.Path
import Archive
import AutomationIO
import Files
import Integrity
import NativeDeps
import Project
import Script

## Immutable native-input packaging, lock validation and installation.
LinkInputs := [].{
	Asset : { asset : Str, sha256 : Str, size : U64 }
	Source : { repository : Str, sha : Str, ref : Str, workflow : Str, input_fingerprint : Str }
	Targets : { arm64mac : Asset, x64mingw : Asset, x64musl : Asset }
	SidecarSubject : { target : Str, asset : Str, sha256 : Str }
	SbomSidecar : { asset : Str, size : U64, sha256 : Str, format : Str, subject : SidecarSubject }
	TargetSidecars : { arm64mac : List(SbomSidecar), x64mingw : List(SbomSidecar), x64musl : List(SbomSidecar) }
	Sidecars : [Absent, Present(TargetSidecars)]
	Manifest : { schema_version : U64, kind : Str, source : Source, assets : Targets, sbom_sidecars : Sidecars }
	Lock : { schema_version : U64, kind : Str, repository : Str, release : Str, manifest : { asset : Str, sha256 : Str }, source : Source, artifacts : Targets, sbom_sidecars : Sidecars }
	Metadata : { schema_version : U64, kind : Str, target : Str, input_fingerprint : Str, files : List(Str), licenses : List(Str) }
	Provenance : { target : Str, repository : Str, release : Str, source_revision : Str, archive : Str, sha256 : Str }
	licenses = ["LICENSE", "THIRD_PARTY_LICENSES.md"]
	limit : U64
	limit = 512 * 1024 * 1024
	sidecar_doc_limit : U64
	sidecar_doc_limit = 16 * 1024 * 1024
	sbom_manifest_limit : U64
	sbom_manifest_limit = 1024 * 1024
	files = |target| Project.library_names(target.spec())
	asset : Targets, Project.Target -> Asset
	asset = |artifacts, target| match target {
		X64Musl => artifacts.x64musl
		Arm64Mac => artifacts.arm64mac
		X64Mingw => artifacts.x64mingw
	}
	sidecars_for : TargetSidecars, Project.Target -> List(SbomSidecar)
	sidecars_for = |sidecars, target| match target {
		X64Musl => sidecars.x64musl
		Arm64Mac => sidecars.arm64mac
		X64Mingw => sidecars.x64mingw
	}

	## What a routine pull request hashes to learn whether the locked release
	## is still the right one. It is cheap, so no pull request rebuilds the
	## libraries to find out.
	##
	## The list is short on purpose: what the libraries are made from, and the
	## files packed beside them. `scripts/native-deps.json` holds the Zig
	## release, the libFuzzer source and the recipe revision, which is raised by
	## hand when a change to the build recipe alters a library byte. No script
	## and no lock file is here, so editing tooling never demands a release.
	##
	## What keeps the revision honest is `check_source!`: the build is
	## byte-reproducible, and the producer rebuilds and compares whenever the
	## recipe is touched.
	fingerprint_inputs = [
		"LICENSE",
		"THIRD_PARTY_LICENSES.md",
		"scripts/native-deps.json",
		"src/macos_compat/sys/syscall.h",
		"src/macos_fuzzer_ext_functions.cpp",
		"src/windows_fuzzer_command.cpp",
	]
	fingerprint! = |root| {
		var $entries = []
		for name in LinkInputs.fingerprint_inputs {
			$entries = $entries.append({ path: name, sha256: Integrity.digest!(Path.join(root, name))? })
		}
		Ok(Integrity.digest_bytes(Json.to_str($entries).to_utf8()))
	}

	## Every file that takes part in building the libraries. A change to one of
	## these is not trusted to leave them alone: pull-request CI and the
	## producer rebuild and compare when any of them is touched, and only then.
	## The producer's `paths` filter repeats the list, and the supply-chain
	## check holds the two together.
	recipe_paths = [
		"Blueprint.lock",
		"Blueprint.roc",
		"scripts/build_platform.roc",
		"scripts/native-deps.json",
		"scripts/src/LinkInputs.roc",
		"scripts/src/NativeDeps.roc",
		"scripts/src/Project.roc",
		"src/macos_compat/**",
		"src/macos_fuzzer_ext_functions.cpp",
		"src/windows_fuzzer_command.cpp",
	]

	## Whether anything in the recipe differs between `base` and the checkout.
	## Anything that prevents a clear "no" is a "yes": an audit that runs
	## needlessly costs a minute, and one that is skipped wrongly costs trust.
	recipe_changed! = |root, base| {
		if !Integrity.is_hex(base, 40) or base == Str.repeat("0", 40) {
			return Ok(Bool.True)
		}
		args = ["diff", "--name-only", "${base}...HEAD", "--"].concat(LinkInputs.recipe_paths.map(|path| Str.replace_each(path, "/**", "")))
		match AutomationIO.text!("git", args, root) {
			Ok(changed) => Ok(!AutomationIO.lines(changed).is_empty())
			Err(_) => Ok(Bool.True)
		}
	}

	## After building every target from source: are the libraries the ones the
	## locked release holds? Meaningful only while the fingerprint says the lock
	## is current. A difference then means the recipe changed the bytes without
	## the recipe revision being raised, or the build stopped being reproducible.
	check_source! = |root, cache| {
		lock = match LinkInputs.read_lock!(root) {
			Ok(current) => current
			Err(_) => return Ok(LockNotCurrent)
		}
		var $different = []
		for target in Project.all_targets {
			(archive, _) = LinkInputs.verify_archive!(root, target, cache)?
			$different = $different.concat(
				Env.with_temp_dir!(
					|temp| {
						staging = Path.join(temp, "locked")
						LinkInputs.extract!(target, archive, staging, lock.source.input_fingerprint)?
						var $changed = []
						for name in LinkInputs.files(target) {
							if Integrity.digest!(Path.join(staging, name))? != Integrity.digest!(Path.join(target.dir(root), name))? {
								$changed = $changed.append("${target.name()}/${name}")
							}
						}
						Ok($changed)
					},
				)?,
			)
		}
		if ($different.is_empty()) Ok(SameBytes(lock.release)) else Ok(DifferentBytes({ release: lock.release, files: $different }))
	}
	metadata : Project.Target, Str -> Metadata
	metadata = |target, fingerprint| { schema_version: 1, kind: "link-inputs", target: target.name(), input_fingerprint: fingerprint, files: LinkInputs.files(target), licenses: LinkInputs.licenses }
	package! = |root, output, source| {
		fingerprint = LinkInputs.fingerprint!(root)?
		actual_source = { ..source, input_fingerprint: fingerprint }
		arm64mac = package_target!(root, output, Project.Target.Arm64Mac, actual_source)?
		x64mingw = package_target!(root, output, Project.Target.X64Mingw, actual_source)?
		x64musl = package_target!(root, output, Project.Target.X64Musl, actual_source)?
		manifest : RawManifestV3
		manifest = {
			schema_version: 3,
			kind: "link-inputs",
			source: actual_source,
			assets: { arm64mac: arm64mac.asset, x64mingw: x64mingw.asset, x64musl: x64musl.asset },
			sbom_sidecars: { arm64mac: arm64mac.sidecars, x64mingw: x64mingw.sidecars, x64musl: x64musl.sidecars },
		}
		AutomationIO.json!(Path.join(output, "build-input-release.json"), manifest)
	}
	parse_manifest : Str -> Try(Manifest, _)
	parse_manifest = |encoded| {
		header : { schema_version : U64 }
		header = Json.parse(encoded)?
		match header.schema_version {
			1 => {
				if encoded.contains("\"sbom_sidecars\"") {
					return Err(UnsupportedLinkInputManifest)
				}
				raw : RawManifestV1
				raw = Json.parse(encoded)?
				Ok({ schema_version: raw.schema_version, kind: raw.kind, source: raw.source, assets: raw.assets, sbom_sidecars: Absent })
			}
			3 => {
				raw : RawManifestV3
				raw = Json.parse(encoded)?
				Ok({ schema_version: raw.schema_version, kind: raw.kind, source: raw.source, assets: raw.assets, sbom_sidecars: Present(raw.sbom_sidecars) })
			}
			_ => Err(UnsupportedLinkInputManifest)
		}
	}
	parse_lock : Str -> Try(Lock, _)
	parse_lock = |encoded| {
		# `targets` is a Roc keyword. Adapt the publisher's literal JSON key only
		# at this boundary; never accept the internal alias in a published lock.
		if encoded.contains("\"artifacts\"") {
			return Err(InvalidLinkInputLockKey)
		}
		rewritten = Str.replace_each(encoded, "\"targets\"", "\"artifacts\"")
		header : { schema_version : U64 }
		header = Json.parse(rewritten)?
		match header.schema_version {
			1 => {
				if encoded.contains("\"sbom_sidecars\"") {
					return Err(UnsupportedLinkInputLock)
				}
				raw : RawLockV1
				raw = Json.parse(rewritten)?
				Ok({
					schema_version: raw.schema_version,
					kind: raw.kind,
					repository: raw.repository,
					release: raw.release,
					manifest: raw.manifest,
					source: raw.source,
					artifacts: raw.artifacts,
					sbom_sidecars: Absent,
				})
			}
			3 => {
				raw : RawLockV3
				raw = Json.parse(rewritten)?
				Ok({
					schema_version: raw.schema_version,
					kind: raw.kind,
					repository: raw.repository,
					release: raw.release,
					manifest: raw.manifest,
					source: raw.source,
					artifacts: raw.artifacts,
					sbom_sidecars: Present(raw.sbom_sidecars),
				})
			}
			_ => Err(UnsupportedLinkInputLock)
		}
	}
	encode_lock : Lock -> Try(Str, _)
	encode_lock = |lock| match (lock.schema_version, lock.sbom_sidecars) {
		(1, Absent) => {
			raw : RawLockV1
			raw = {
				schema_version: lock.schema_version,
				kind: lock.kind,
				repository: lock.repository,
				release: lock.release,
				manifest: lock.manifest,
				source: lock.source,
				artifacts: lock.artifacts,
			}
			Ok(Str.replace_each(Json.to_str(raw), "\"artifacts\"", "\"targets\""))
		}
		(3, Present(sbom_sidecars)) => {
			raw : RawLockV3
			raw = {
				schema_version: lock.schema_version,
				kind: lock.kind,
				repository: lock.repository,
				release: lock.release,
				manifest: lock.manifest,
				source: lock.source,
				artifacts: lock.artifacts,
				sbom_sidecars,
			}
			Ok(Str.replace_each(Json.to_str(raw), "\"artifacts\"", "\"targets\""))
		}
		_ => Err(UnsupportedLinkInputLock)
	}
	validate_lock : Lock, Str -> Try(Lock, _)
	validate_lock = |lock, fingerprint| {
		if (lock.schema_version != 1 and lock.schema_version != 3) or lock.kind != "link-inputs" {
			return Err(UnsupportedLinkInputLock)
		}
		if !valid_repository(lock.repository) or lock.manifest.asset != "build-input-release.json" or !Integrity.is_hex(lock.manifest.sha256, 64) {
			return Err(InvalidLinkInputManifest)
		}
		if lock.release != "linker-inputs-sha256-${lock.manifest.sha256}" {
			return Err(ReleaseMustIdentifyManifest)
		}
		source = lock.source
		if source.repository != lock.repository or !Integrity.is_hex(source.sha, 40) or !Script.starts_with(source.ref, "refs/heads/") or !Files.safe_name(source.ref) or source.workflow != "${lock.repository}/.github/workflows/link-inputs.yml" or !Integrity.is_hex(source.input_fingerprint, 64) {
			return Err(InvalidLinkInputSource)
		}
		for target in Project.all_targets {
			item = LinkInputs.asset(lock.artifacts, target)
			if item.asset != "link-inputs-${target.name()}.tar" or !Integrity.is_hex(item.sha256, 64) or item.size == 0 or item.size > LinkInputs.limit {
				return Err(InvalidLinkInputAsset(target.name()))
			}
		}
		match (lock.schema_version, lock.sbom_sidecars) {
			(1, Absent) => {}
			(1, Present(_)) => return Err(UnsupportedLinkInputLock)
			(3, Absent) => return Err(MissingSbomSidecars)
			(3, Present(sidecars)) =>
				for target in Project.all_targets {
					item = LinkInputs.asset(lock.artifacts, target)
					validate_target_sidecars(target, item, LinkInputs.sidecars_for(sidecars, target))?
				}
			_ => return Err(UnsupportedLinkInputLock)
		}
		if source.input_fingerprint != fingerprint {
			return Err(StaleLinkInputLockPublishReviewedInputs)
		}
		Ok(lock)
	}
	read_lock! = |root| {
		encoded = Path.read_utf8!(Path.join(root, "native-libraries.lock.json"))?
		lock = LinkInputs.parse_lock(encoded)?
		LinkInputs.validate_lock(lock, LinkInputs.fingerprint!(root)?)
	}
	cache_identity! = |root, target| {
		lock = LinkInputs.read_lock!(root)?
		item = LinkInputs.asset(lock.artifacts, target)
		Ok("${lock.manifest.sha256}-${item.sha256}-${item.size.to_str()}")
	}
	verify_archive! = |root, target, cache| {
		lock = LinkInputs.read_lock!(root)?
		base = "https://github.com/${lock.repository}/releases/download/${lock.release}"
		manifest_path = Path.join(cache, lock.manifest.asset)
		AutomationIO.verified_download!("${base}/${lock.manifest.asset}", manifest_path, lock.manifest.sha256)?
		manifest = LinkInputs.parse_manifest(Path.read_utf8!(manifest_path)?)?
		if !manifests_equal(manifest, { schema_version: lock.schema_version, kind: lock.kind, source: lock.source, assets: lock.artifacts, sbom_sidecars: lock.sbom_sidecars }) {
			return Err(ManifestDisagreesWithLock)
		}
		item = LinkInputs.asset(lock.artifacts, target)
		archive = Path.join(cache, item.asset)
		AutomationIO.verified_download!("${base}/${item.asset}", archive, item.sha256)?
		if Path.read_bytes!(archive)?.len() != item.size {
			return Err(ArchiveSizeDisagreesWithLock)
		}
		Ok((archive, lock))
	}
	extract! = |target, archive, destination, fingerprint| {
		entries = Archive.entries!(Archive.Format.Tar, archive, LinkInputs.limit)?
		expected = ["link-inputs.json"].concat(LinkInputs.files(target)).concat(LinkInputs.licenses)
		if entries.len() != expected.len() or entries.any(|entry| entry.directory or !expected.contains(entry.name)) {
			return Err(LinkInputInventoryMismatch)
		}
		_ = Archive.extract!(Archive.Format.Tar, archive, destination, LinkInputs.limit)?
		actual_metadata : Metadata
		actual_metadata = Json.parse(Path.read_utf8!(Path.join(destination, "link-inputs.json"))?)?
		if actual_metadata != LinkInputs.metadata(target, fingerprint) {
			return Err(LinkInputMetadataMismatch)
		}
		Ok({})
	}
	install! = |root, target, cache| {
		(archive, lock) = LinkInputs.verify_archive!(root, target, cache)?
		destination = target.dir(root)
		provenance_path = Path.join(destination, "NATIVE_LIBRARIES.json")
		Env.with_temp_dir!(
			|temp| {
				staging = Path.join(temp, "inputs")
				LinkInputs.extract!(target, archive, staging, lock.source.input_fingerprint)?
				if Path.exists!(provenance_path)? {
					Path.delete!(provenance_path)?
				}
				for name in LinkInputs.files(target) {
					Path.copy!(Path.join(staging, name), Path.join(destination, name))?
				}
				AutomationIO.json!(provenance_path, provenance(lock, target))
			},
		)
	}
	check_installed! = |root| {
		lock = LinkInputs.read_lock!(root)?
		for target in Project.all_targets {
			actual : Provenance
			actual = Json.parse(Path.read_utf8!(Path.join(target.dir(root), "NATIVE_LIBRARIES.json"))?)?
			if actual != provenance(lock, target) {
				return Err(InstalledProvenanceMismatch(target.name()))
			}
		}
		Ok({})
	}
}

RawManifestV1 : { schema_version : U64, kind : Str, source : LinkInputs.Source, assets : LinkInputs.Targets }

RawManifestV3 : { schema_version : U64, kind : Str, source : LinkInputs.Source, assets : LinkInputs.Targets, sbom_sidecars : LinkInputs.TargetSidecars }

RawLockV1 : { schema_version : U64, kind : Str, repository : Str, release : Str, manifest : { asset : Str, sha256 : Str }, source : LinkInputs.Source, artifacts : LinkInputs.Targets }

RawLockV3 : { schema_version : U64, kind : Str, repository : Str, release : Str, manifest : { asset : Str, sha256 : Str }, source : LinkInputs.Source, artifacts : LinkInputs.Targets, sbom_sidecars : LinkInputs.TargetSidecars }

PackedMember : { name : Str, sha256 : Str, size : U64 }

ManifestSidecarEntry : { filename : Str, format : Str, sha256 : Str, size : U64 }

manifests_equal : LinkInputs.Manifest, LinkInputs.Manifest -> Bool
manifests_equal = |left, right|
	left.schema_version == right.schema_version
		and left.kind == right.kind
		and left.source == right.source
		and left.assets == right.assets
		and match (left.sbom_sidecars, right.sbom_sidecars) {
			(Absent, Absent) => Bool.True
			(Present(a), Present(b)) => a == b
			_ => Bool.False
		}

sidecar_format_spec : Str -> Try({ suffix : Str, max_size : U64, is_doc : Bool }, [UnknownFormat])
sidecar_format_spec = |format| match format {
	"spdx-3.0.1" => Ok({ suffix: ".spdx.json", max_size: LinkInputs.sidecar_doc_limit, is_doc: Bool.True })
	"spdx-2.3" => Ok({ suffix: ".spdx-2.3.json", max_size: LinkInputs.sidecar_doc_limit, is_doc: Bool.True })
	"cyclonedx-1.7" => Ok({ suffix: ".cdx.json", max_size: LinkInputs.sidecar_doc_limit, is_doc: Bool.True })
	"sbom-manifest" => Ok({ suffix: ".sbom-manifest.json", max_size: LinkInputs.sbom_manifest_limit, is_doc: Bool.False })
	_ => Err(UnknownFormat)
}

validate_target_sidecars : Project.Target, LinkInputs.Asset, List(LinkInputs.SbomSidecar) -> Try({}, _)
validate_target_sidecars = |target, item, entries| {
	if entries.len() < 1 or entries.len() > 4 {
		return Err(InvalidSbomSidecars(target.name()))
	}
	var $seen_formats = []
	var $has_doc = Bool.False
	for entry in entries {
		spec = match sidecar_format_spec(entry.format) {
			Ok(value) => value
			Err(_) => return Err(InvalidSbomSidecarFormat(target.name(), entry.format))
		}
		if $seen_formats.contains(entry.format) {
			return Err(DuplicateSbomSidecarFormat(target.name(), entry.format))
		}
		$seen_formats = $seen_formats.append(entry.format)
		if spec.is_doc {
			$has_doc = Bool.True
		}
		if entry.asset != "${item.asset}${spec.suffix}" {
			return Err(InvalidSbomSidecarAsset(target.name(), entry.asset))
		}
		if !Integrity.is_hex(entry.sha256, 64) {
			return Err(InvalidSbomSidecarHash(target.name(), entry.asset))
		}
		if entry.size == 0 or entry.size > spec.max_size {
			return Err(InvalidSbomSidecarSize(target.name(), entry.asset))
		}
		if entry.subject != { target: target.name(), asset: item.asset, sha256: item.sha256 } {
			return Err(InvalidSbomSidecarSubject(target.name(), entry.asset))
		}
	}
	if !$has_doc {
		return Err(MissingSbomDocumentSidecar(target.name()))
	}
	Ok({})
}

valid_repository = |value| match Str.split_on(value, "/") {
	[owner, name] => Files.safe_name(owner) and Files.safe_name(name)
	_ => Bool.False
}

provenance = |lock, target| {
	item = LinkInputs.asset(lock.artifacts, target)
	{ target: target.name(), repository: lock.repository, release: lock.release, source_revision: lock.source.sha, archive: item.asset, sha256: item.sha256 }
}

json_str : Str -> Str
json_str = |value| Json.to_str(value)

json_u64 : U64 -> Str
json_u64 = |value| value.to_str()

json_bool : Bool -> Str
json_bool = |value| if (value) "true" else "false"

json_arr : List(Str) -> Str
json_arr = |items| "[${Str.join_with(items, ",")}]"

json_obj : List((Str, Str)) -> Str
json_obj = |fields| "{${Str.join_with(fields.map(|(k, v)| "${Json.to_str(k)}:${v}"), ",")}}"

sanitize_id : Str -> Str
sanitize_id = |name|
	name
		|> Str.replace_each("+", "p")
		|> Str.replace_each("_", "-")
		|> Str.replace_each(".", "-")

hex_variant_char : U8 -> Str
hex_variant_char = |byte| {
	nibble = if (byte >= '0' and byte <= '9') (byte - '0') else if (byte >= 'a' and byte <= 'f') (byte - 'a' + 10) else 0
	match nibble % 4 {
		0 => "8"
		1 => "9"
		2 => "a"
		_ => "b"
	}
}

deterministic_uuid : Str -> Str
deterministic_uuid = |sha256| {
	bytes = sha256.to_utf8()
	slice = |start, count| Str.from_utf8_lossy(bytes.drop_first(start).take_first(count))
	variant = match bytes.get(16) {
		Ok(byte) => hex_variant_char(byte)
		Err(_) => "8"
	}
	"urn:uuid:${slice(0, 8)}-${slice(8, 4)}-8${slice(13, 3)}-${variant}${slice(17, 3)}-${slice(20, 12)}"
}

member_info : Str, Str -> { description : Str, license : Str, purpose : Str, cdx_type : Str, version : Str }
member_info = |name, subject_version| match name {
	"libfuzzer.a" | "libfuzzer.lib" => {
		description: "LLVM libFuzzer from libfuzzer-sys",
		license: "Apache-2.0 WITH LLVM-exception",
		purpose: "library",
		cdx_type: "library",
		version: NativeDeps.current.libfuzzer.version,
	}
	"libc++.a" | "c++.lib" => {
		description: "LLVM libc++ as bundled by Zig",
		license: "Apache-2.0 WITH LLVM-exception",
		purpose: "library",
		cdx_type: "library",
		version: NativeDeps.current.zig_version,
	}
	"libc++abi.a" | "c++abi.lib" => {
		description: "LLVM libc++abi as bundled by Zig",
		license: "Apache-2.0 WITH LLVM-exception",
		purpose: "library",
		cdx_type: "library",
		version: NativeDeps.current.zig_version,
	}
	"libunwind.a" | "unwind.lib" => {
		description: "LLVM libunwind as bundled by Zig",
		license: "Apache-2.0 WITH LLVM-exception",
		purpose: "library",
		cdx_type: "library",
		version: NativeDeps.current.zig_version,
	}
	"libcompiler_rt.a" | "compiler_rt.lib" => {
		description: "Zig/LLVM compiler-rt runtime as bundled by Zig",
		license: "Apache-2.0 WITH LLVM-exception",
		purpose: "library",
		cdx_type: "library",
		version: NativeDeps.current.zig_version,
	}
	"libc.a" => {
		description: "musl libc as bundled by Zig",
		license: "MIT",
		purpose: "library",
		cdx_type: "library",
		version: NativeDeps.current.zig_version,
	}
	"rcrt1.o" => {
		description: "musl C runtime startup object as bundled by Zig",
		license: "MIT",
		purpose: "library",
		cdx_type: "library",
		version: NativeDeps.current.zig_version,
	}
	"libzigc.a" | "zigc.lib" => {
		description: "Zig C runtime library as bundled by Zig",
		license: "MIT",
		purpose: "library",
		cdx_type: "library",
		version: NativeDeps.current.zig_version,
	}
	"crt2.obj" | "libmingw32.lib" => {
		description: "MinGW-w64 C runtime as bundled by Zig",
		license: "ZPL-2.1",
		purpose: "library",
		cdx_type: "library",
		version: NativeDeps.current.zig_version,
	}
	"advapi32.lib" | "bcrypt.lib" | "kernel32.lib" | "ntdll.lib" | "psapi.lib" | "shell32.lib" | "user32.lib" | "ws2_32.lib" => {
		description: "Windows system DLL import stub generated from Zig MinGW-w64 definitions",
		license: "ZPL-2.1",
		purpose: "library",
		cdx_type: "library",
		version: NativeDeps.current.zig_version,
	}
	_ if Script.starts_with(name, "api-ms-win-crt-") => {
		description: "MinGW-w64 UCRT DLL import stub generated from Zig definitions",
		license: "ZPL-2.1",
		purpose: "library",
		cdx_type: "library",
		version: NativeDeps.current.zig_version,
	}
	"LICENSE" => {
		description: "Repository license notice",
		license: "MIT",
		purpose: "documentation",
		cdx_type: "file",
		version: subject_version,
	}
	"THIRD_PARTY_LICENSES.md" => {
		description: "Third-party license notices for packed native libraries",
		license: "NOASSERTION",
		purpose: "documentation",
		cdx_type: "file",
		version: subject_version,
	}
	_ => {
		description: "Packed linker-input archive member",
		license: "NOASSERTION",
		purpose: "file",
		cdx_type: "file",
		version: subject_version,
	}
}

render_spdx3 : LinkInputs.Source, Project.Target, Str, Str, Str, Str, List(PackedMember) -> Str
render_spdx3 = |source, target, asset, archive_sha256, subject_version, namespace, members| {
	agent_id = "${namespace}#Agent/producer"
	doc_id = "${namespace}#spdx/document"
	subject_id = "${namespace}#Subject"
	rel_id = "${namespace}#Relationship/contains"
	comment_json = json_obj([("target", json_str(target.name()))])
	member_ids = members.map(|member| "${namespace}#Package/${sanitize_id(member.name)}")
	all_elements = [subject_id].concat(member_ids).append(rel_id)
	creation_info = json_obj([
		("@id", json_str("_:creationinfo")),
		("type", json_str("CreationInfo")),
		("specVersion", json_str("3.0.1")),
		("createdBy", json_arr([json_str(agent_id)])),
	])
	agent = json_obj([
		("type", json_str("SoftwareAgent")),
		("spdxId", json_str(agent_id)),
		("creationInfo", json_str("_:creationinfo")),
		("name", json_str(source.workflow)),
	])
	doc = json_obj([
		("type", json_str("SpdxDocument")),
		("spdxId", json_str(doc_id)),
		("creationInfo", json_str("_:creationinfo")),
		("name", json_str(asset)),
		("profileConformance", json_arr([json_str("core"), json_str("software")])),
		("dataLicense", json_str("CC0-1.0")),
		("rootElement", json_arr([json_str(subject_id)])),
		("element", json_arr(all_elements.map(json_str))),
	])
	subject_pkg = json_obj([
		("type", json_str("software_Package")),
		("spdxId", json_str(subject_id)),
		("creationInfo", json_str("_:creationinfo")),
		("name", json_str(asset)),
		("software_packageVersion", json_str(subject_version)),
		("software_primaryPurpose", json_str("archive")),
		("comment", json_str(comment_json)),
		(
			"verifiedUsing",
			json_arr([
				json_obj([
					("type", json_str("Hash")),
					("algorithm", json_str("sha256")),
					("hashValue", json_str(archive_sha256)),
				]),
			]),
		),
	])
	member_pkgs = members.map(
		|member| {
			info = member_info(member.name, subject_version)
			json_obj([
				("type", json_str("software_Package")),
				("spdxId", json_str("${namespace}#Package/${sanitize_id(member.name)}")),
				("creationInfo", json_str("_:creationinfo")),
				("name", json_str(member.name)),
				("software_packageVersion", json_str(info.version)),
				("software_primaryPurpose", json_str(info.purpose)),
				("description", json_str(info.description)),
				(
					"verifiedUsing",
					json_arr([
						json_obj([
							("type", json_str("Hash")),
							("algorithm", json_str("sha256")),
							("hashValue", json_str(member.sha256)),
						]),
					]),
				),
			])
		},
	)
	contains_rel = json_obj([
		("type", json_str("Relationship")),
		("spdxId", json_str(rel_id)),
		("creationInfo", json_str("_:creationinfo")),
		("from", json_str(subject_id)),
		("relationshipType", json_str("contains")),
		("to", json_arr(member_ids.map(json_str))),
	])
	graph = [creation_info, agent, doc, subject_pkg].concat(member_pkgs).append(contains_rel)
	json_obj([
		("@context", json_str("https://spdx.org/rdf/3.0.1/spdx-context.jsonld")),
		("@graph", json_arr(graph)),
	])
}

render_cdx : LinkInputs.Source, Project.Target, Str, Str, Str, List(PackedMember) -> Str
render_cdx = |source, target, asset, archive_sha256, subject_version, members| {
	subject_component = json_obj([
		("bom-ref", json_str("Subject")),
		("type", json_str("library")),
		("name", json_str(asset)),
		("version", json_str(subject_version)),
		(
			"hashes",
			json_arr([
				json_obj([("alg", json_str("SHA-256")), ("content", json_str(archive_sha256))]),
			]),
		),
		(
			"properties",
			json_arr([
				json_obj([("name", json_str("blueprint:target")), ("value", json_str(target.name()))]),
				json_obj([("name", json_str("roc-star:input-fingerprint")), ("value", json_str(source.input_fingerprint))]),
				json_obj([("name", json_str("roc-star:source-sha")), ("value", json_str(source.sha))]),
			]),
		),
	])
	components = members.map(
		|member| {
			info = member_info(member.name, subject_version)
			json_obj([
				("bom-ref", json_str(sanitize_id(member.name))),
				("type", json_str(info.cdx_type)),
				("name", json_str(member.name)),
				("version", json_str(info.version)),
				("description", json_str(info.description)),
				(
					"hashes",
					json_arr([
						json_obj([("alg", json_str("SHA-256")), ("content", json_str(member.sha256))]),
					]),
				),
			])
		},
	)
	json_obj([
		("bomFormat", json_str("CycloneDX")),
		("specVersion", json_str("1.7")),
		("serialNumber", json_str(deterministic_uuid(archive_sha256))),
		("version", json_u64(1)),
		("metadata", json_obj([("component", subject_component)])),
		("components", json_arr(components)),
	])
}

render_spdx23 : LinkInputs.Source, Project.Target, Str, Str, Str, Str, List(PackedMember) -> Str
render_spdx23 = |source, target, asset, archive_sha256, subject_version, namespace, members| {
	comment_json = json_obj([("target", json_str(target.name()))])
	subject_pkg = json_obj([
		("SPDXID", json_str("SPDXRef-Subject")),
		("name", json_str(asset)),
		("versionInfo", json_str(subject_version)),
		("downloadLocation", json_str("NOASSERTION")),
		("filesAnalyzed", json_bool(Bool.False)),
		("comment", json_str(comment_json)),
		(
			"checksums",
			json_arr([
				json_obj([("algorithm", json_str("SHA256")), ("checksumValue", json_str(archive_sha256))]),
			]),
		),
	])
	member_pkgs = members.map(
		|member| {
			info = member_info(member.name, subject_version)
			json_obj([
				("SPDXID", json_str("SPDXRef-Package-${sanitize_id(member.name)}")),
				("name", json_str(member.name)),
				("versionInfo", json_str(info.version)),
				("downloadLocation", json_str("NOASSERTION")),
				("filesAnalyzed", json_bool(Bool.False)),
				("description", json_str(info.description)),
				("licenseConcluded", json_str(info.license)),
				(
					"checksums",
					json_arr([
						json_obj([("algorithm", json_str("SHA256")), ("checksumValue", json_str(member.sha256))]),
					]),
				),
			])
		},
	)
	describes_rel = json_obj([
		("spdxElementId", json_str("SPDXRef-DOCUMENT")),
		("relationshipType", json_str("DESCRIBES")),
		("relatedSpdxElement", json_str("SPDXRef-Subject")),
	])
	contains_rels = members.map(
		|member| json_obj([
			("spdxElementId", json_str("SPDXRef-Subject")),
			("relationshipType", json_str("CONTAINS")),
			("relatedSpdxElement", json_str("SPDXRef-Package-${sanitize_id(member.name)}")),
		]),
	)
	json_obj([
		("spdxVersion", json_str("SPDX-2.3")),
		("dataLicense", json_str("CC0-1.0")),
		("SPDXID", json_str("SPDXRef-DOCUMENT")),
		("name", json_str(asset)),
		("documentNamespace", json_str(namespace)),
		("creationInfo", json_obj([("creators", json_arr([json_str("Tool: ${source.workflow}")]))])),
		("documentDescribes", json_arr([json_str("SPDXRef-Subject")])),
		("packages", json_arr([subject_pkg].concat(member_pkgs))),
		("relationships", json_arr([describes_rel].concat(contains_rels))),
	])
}

render_sbom_manifest : Str, Str, Project.Target, Str, U64, List(ManifestSidecarEntry) -> Str
render_sbom_manifest = |asset, subject_version, target, archive_sha256, archive_size, doc_entries| {
	subject = json_obj([
		("filename", json_str(asset)),
		("version", json_str(subject_version)),
		("target", json_str(target.name())),
		("sha256", json_str(archive_sha256)),
		("size", json_u64(archive_size)),
	])
	sidecars = doc_entries.map(
		|entry| json_obj([
			("filename", json_str(entry.filename)),
			("format", json_str(entry.format)),
			("sha256", json_str(entry.sha256)),
			("size", json_u64(entry.size)),
		]),
	)
	json_obj([
		("profile", json_str("blueprint-spdx-3.0-v2")),
		("subject", subject),
		("sidecars", json_arr(sidecars)),
	])
}

write_sidecar! : Path, Str, Str, Str, LinkInputs.SidecarSubject => Try(LinkInputs.SbomSidecar, _)
write_sidecar! = |output, filename, format, content, subject| {
	bytes = "${content}\n".to_utf8()
	AutomationIO.write!(Path.join(output, filename), bytes)?
	Ok({ asset: filename, size: bytes.len(), sha256: Integrity.digest_bytes(bytes), format, subject })
}

package_target! = |root, output, target, source| Env.with_temp_dir!(
	|staging| {
		var $members = []
		for name in LinkInputs.files(target) {
			staged = Path.join(staging, name)
			Path.copy!(Path.join(target.dir(root), name), staged)?
			bytes = Path.read_bytes!(staged)?
			$members = $members.append({ name, sha256: Integrity.digest_bytes(bytes), size: bytes.len() })
		}
		for name in LinkInputs.licenses {
			staged = Path.join(staging, name)
			Path.copy!(Path.join(root, name), staged)?
			bytes = Path.read_bytes!(staged)?
			$members = $members.append({ name, sha256: Integrity.digest_bytes(bytes), size: bytes.len() })
		}
		AutomationIO.json!(Path.join(staging, "link-inputs.json"), LinkInputs.metadata(target, source.input_fingerprint))?
		asset = "link-inputs-${target.name()}.tar"
		archive = Path.join(output, asset)
		Archive.pack!(Archive.Format.Tar, staging, ["link-inputs.json"].concat(LinkInputs.files(target)).concat(LinkInputs.licenses), archive)?
		archive_bytes = Path.read_bytes!(archive)?
		archive_sha256 = Integrity.digest_bytes(archive_bytes)
		archive_size = archive_bytes.len()
		subject_version = "recipe-${NativeDeps.current.recipe_revision.to_str()}"
		namespace = "https://github.com/${source.repository}/sbom/${source.sha}/${asset}/${subject_version}"
		subject : LinkInputs.SidecarSubject
		subject = { target: target.name(), asset, sha256: archive_sha256 }
		spdx3 = write_sidecar!(
			output,
			"${asset}.spdx.json",
			"spdx-3.0.1",
			render_spdx3(source, target, asset, archive_sha256, subject_version, namespace, $members),
			subject,
		)?
		spdx23 = write_sidecar!(
			output,
			"${asset}.spdx-2.3.json",
			"spdx-2.3",
			render_spdx23(source, target, asset, archive_sha256, subject_version, namespace, $members),
			subject,
		)?
		cdx = write_sidecar!(
			output,
			"${asset}.cdx.json",
			"cyclonedx-1.7",
			render_cdx(source, target, asset, archive_sha256, subject_version, $members),
			subject,
		)?
		doc_entries = [spdx3, spdx23, cdx].map(|entry| { filename: entry.asset, format: entry.format, sha256: entry.sha256, size: entry.size })
		sbom_manifest = write_sidecar!(
			output,
			"${asset}.sbom-manifest.json",
			"sbom-manifest",
			render_sbom_manifest(asset, subject_version, target, archive_sha256, archive_size, doc_entries),
			subject,
		)?
		Ok({ asset: { asset, sha256: archive_sha256, size: archive_size }, sidecars: [spdx3, spdx23, cdx, sbom_manifest] })
	},
)

sample_hash = |ch| Str.repeat(ch, 64)

sample_source : LinkInputs.Source
sample_source = {
	repository: "owner/repo",
	sha: Str.repeat("a", 40),
	ref: "refs/heads/main",
	workflow: "owner/repo/.github/workflows/link-inputs.yml",
	input_fingerprint: sample_hash("f"),
}

sample_artifacts : LinkInputs.Targets
sample_artifacts = {
	arm64mac: { asset: "link-inputs-arm64mac.tar", sha256: sample_hash("1"), size: 1024 },
	x64mingw: { asset: "link-inputs-x64mingw.tar", sha256: sample_hash("7"), size: 3072 },
	x64musl: { asset: "link-inputs-x64musl.tar", sha256: sample_hash("2"), size: 2048 },
}

sample_sidecars_for : Str, Str, Str -> List(LinkInputs.SbomSidecar)
sample_sidecars_for = |target_name, archive_name, archive_sha| {
	subject = { target: target_name, asset: archive_name, sha256: archive_sha }
	[
		{ asset: "${archive_name}.spdx.json", size: 256, sha256: sample_hash("3"), format: "spdx-3.0.1", subject },
		{ asset: "${archive_name}.spdx-2.3.json", size: 256, sha256: sample_hash("4"), format: "spdx-2.3", subject },
		{ asset: "${archive_name}.cdx.json", size: 256, sha256: sample_hash("5"), format: "cyclonedx-1.7", subject },
		{ asset: "${archive_name}.sbom-manifest.json", size: 128, sha256: sample_hash("6"), format: "sbom-manifest", subject },
	]
}

sample_lock_v1 : LinkInputs.Lock
sample_lock_v1 = {
	schema_version: 1,
	kind: "link-inputs",
	repository: "owner/repo",
	release: "linker-inputs-sha256-${sample_hash("b")}",
	manifest: { asset: "build-input-release.json", sha256: sample_hash("b") },
	source: sample_source,
	artifacts: sample_artifacts,
	sbom_sidecars: Absent,
}

sample_sidecars : LinkInputs.TargetSidecars
sample_sidecars = {
	arm64mac: sample_sidecars_for("arm64mac", "link-inputs-arm64mac.tar", sample_hash("1")),
	x64mingw: sample_sidecars_for("x64mingw", "link-inputs-x64mingw.tar", sample_hash("7")),
	x64musl: sample_sidecars_for("x64musl", "link-inputs-x64musl.tar", sample_hash("2")),
}

sample_lock_v3 : LinkInputs.Lock
sample_lock_v3 = { ..sample_lock_v1, schema_version: 3, sbom_sidecars: Present(sample_sidecars) }

## validate_lock accepts a valid schema-1 lock without SBOM sidecars.
expect LinkInputs.validate_lock(sample_lock_v1, sample_hash("f")) |> Try.is_ok

## validate_lock rejects a schema-1 lock that carries unexpected SBOM sidecars.
expect LinkInputs.validate_lock({ ..sample_lock_v1, sbom_sidecars: Present(sample_sidecars) }, sample_hash("f")) |> Try.is_err

## validate_lock accepts a valid schema-3 lock with bound per-target SBOM sidecars.
expect LinkInputs.validate_lock(sample_lock_v3, sample_hash("f")) |> Try.is_ok

## validate_lock rejects a schema-3 lock missing SBOM sidecars.
expect LinkInputs.validate_lock({ ..sample_lock_v3, sbom_sidecars: Absent }, sample_hash("f")) |> Try.is_err

## validate_lock rejects a schema-3 lock with a tampered sidecar subject hash.
expect {
	bad_entry = {
		asset: "link-inputs-arm64mac.tar.spdx.json",
		size: 256,
		sha256: sample_hash("3"),
		format: "spdx-3.0.1",
		subject: { target: "arm64mac", asset: "link-inputs-arm64mac.tar", sha256: sample_hash("0") },
	}
	bad_lock = { ..sample_lock_v3, sbom_sidecars: Present({ ..sample_sidecars, arm64mac: [bad_entry] }) }
	LinkInputs.validate_lock(bad_lock, sample_hash("f")) |> Try.is_err
}

## validate_lock rejects a schema-3 lock with a tampered sidecar subject target.
expect {
	bad_entry = {
		asset: "link-inputs-arm64mac.tar.spdx.json",
		size: 256,
		sha256: sample_hash("3"),
		format: "spdx-3.0.1",
		subject: { target: "x64musl", asset: "link-inputs-arm64mac.tar", sha256: sample_hash("1") },
	}
	bad_lock = { ..sample_lock_v3, sbom_sidecars: Present({ ..sample_sidecars, arm64mac: [bad_entry] }) }
	LinkInputs.validate_lock(bad_lock, sample_hash("f")) |> Try.is_err
}

## validate_lock rejects a schema-3 lock with an unknown sidecar format.
expect {
	bad_entry = {
		asset: "link-inputs-arm64mac.tar.spdx.json",
		size: 256,
		sha256: sample_hash("3"),
		format: "spdx-1.0",
		subject: { target: "arm64mac", asset: "link-inputs-arm64mac.tar", sha256: sample_hash("1") },
	}
	bad_lock = { ..sample_lock_v3, sbom_sidecars: Present({ ..sample_sidecars, arm64mac: [bad_entry] }) }
	LinkInputs.validate_lock(bad_lock, sample_hash("f")) |> Try.is_err
}

## validate_lock rejects a schema-3 lock with a duplicate sidecar format.
expect {
	dup_entry = {
		asset: "link-inputs-arm64mac.tar.spdx.json",
		size: 256,
		sha256: sample_hash("3"),
		format: "spdx-3.0.1",
		subject: { target: "arm64mac", asset: "link-inputs-arm64mac.tar", sha256: sample_hash("1") },
	}
	bad_lock = { ..sample_lock_v3, sbom_sidecars: Present({ ..sample_sidecars, arm64mac: [dup_entry, dup_entry] }) }
	LinkInputs.validate_lock(bad_lock, sample_hash("f")) |> Try.is_err
}

## validate_lock rejects a schema-3 lock with a wrong sidecar filename suffix.
expect {
	bad_entry = {
		asset: "link-inputs-arm64mac.tar.cdx.json",
		size: 256,
		sha256: sample_hash("3"),
		format: "spdx-3.0.1",
		subject: { target: "arm64mac", asset: "link-inputs-arm64mac.tar", sha256: sample_hash("1") },
	}
	bad_lock = { ..sample_lock_v3, sbom_sidecars: Present({ ..sample_sidecars, arm64mac: [bad_entry] }) }
	LinkInputs.validate_lock(bad_lock, sample_hash("f")) |> Try.is_err
}

## validate_lock rejects a schema-3 lock with a malformed sidecar hash or zero size.
expect {
	bad_hash = {
		asset: "link-inputs-arm64mac.tar.spdx.json",
		size: 256,
		sha256: "not-a-sha256",
		format: "spdx-3.0.1",
		subject: { target: "arm64mac", asset: "link-inputs-arm64mac.tar", sha256: sample_hash("1") },
	}
	bad_size = { ..bad_hash, sha256: sample_hash("3"), size: 0 }
	(LinkInputs.validate_lock({ ..sample_lock_v3, sbom_sidecars: Present({ ..sample_sidecars, arm64mac: [bad_hash] }) }, sample_hash("f")) |> Try.is_err)
		and (LinkInputs.validate_lock({ ..sample_lock_v3, sbom_sidecars: Present({ ..sample_sidecars, arm64mac: [bad_size] }) }, sample_hash("f")) |> Try.is_err)
}

## validate_lock rejects a schema-3 lock listing only sbom-manifest with no SBOM document.
expect {
	only_manifest = {
		asset: "link-inputs-arm64mac.tar.sbom-manifest.json",
		size: 128,
		sha256: sample_hash("6"),
		format: "sbom-manifest",
		subject: { target: "arm64mac", asset: "link-inputs-arm64mac.tar", sha256: sample_hash("1") },
	}
	bad_lock = { ..sample_lock_v3, sbom_sidecars: Present({ ..sample_sidecars, arm64mac: [only_manifest] }) }
	LinkInputs.validate_lock(bad_lock, sample_hash("f")) |> Try.is_err
}

## parse_lock round-trips both schema-1 and schema-3 locks and rejects unexpected schema-1 sbom_sidecars.
expect {
	v1_ok = match LinkInputs.encode_lock(sample_lock_v1) {
		Ok(raw) => match LinkInputs.parse_lock(raw) {
			Ok(parsed) => LinkInputs.validate_lock(parsed, sample_hash("f")) |> Try.is_ok
			Err(_) => Bool.False
		}
		Err(_) => Bool.False
	}
	v3_ok = match LinkInputs.encode_lock(sample_lock_v3) {
		Ok(raw) => match LinkInputs.parse_lock(raw) {
			Ok(parsed) => LinkInputs.validate_lock(parsed, sample_hash("f")) |> Try.is_ok
			Err(_) => Bool.False
		}
		Err(_) => Bool.False
	}
	v1_with_sidecars_err = match LinkInputs.encode_lock(sample_lock_v1) {
		Ok(raw) => LinkInputs.parse_lock(Str.replace_each(raw, "\"kind\":\"link-inputs\"", "\"kind\":\"link-inputs\",\"sbom_sidecars\":{}")) |> Try.is_err
		Err(_) => Bool.False
	}
	v1_ok and v3_ok and v1_with_sidecars_err
}

## deterministic_uuid produces a valid RFC 4122/9562 v8 URN deterministically from a SHA-256 hex digest.
expect deterministic_uuid("09077b51d86d516107c2e1e1f449c70412112c75880ab049165a682ccd2c18f3") == "urn:uuid:09077b51-d86d-8161-87c2-e1e1f449c704"
