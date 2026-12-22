import Script

## The dashboard files the host embeds: what each one is made from, and how a
## rebuilt set is compared with the committed one.
ReportAssets := [].{

	## The roc-signals release whose browser runtime the host serves. It must be
	## the release `report/app/main.roc` names as its platform.
	signals_version = "0.10.1"

	## Each runtime file of that release and its SHA-256.
	runtime_files : List({ name : Str, sha256 : Str })
	runtime_files = [
		{ name: "runtime.mjs", sha256: "396dc80c270a5f3831fb87fbc2de50e1376f649d466bc830a1573f79e0f21871" },
		{ name: "startup.mjs", sha256: "666d6561aef4b18601bfc4097a4c96c98978f63a693ceeb4cf01664cb199e38e" },
		{ name: "environment.mjs", sha256: "c4fd211f030496dc34ccd335b257965e52a16e478a19c68b45a1c2373d7291b7" },
		{ name: "worker.mjs", sha256: "e4bffd0157058fedbf28c822b7c2e77383f75c448549be81c64b718808b4a365" },
		{ name: "file-service.mjs", sha256: "7d5f344fbf3b5acc09fcadf4996be2aa95ea743376308bfab9d9199ecaed8afb" },
		{ name: "handoffs.mjs", sha256: "90f6a1fb095df7fc391b458f8dfc86ed60d7d6b3094388df8a9c35a5f382dff2" },
	]

	## Every embedded file, in the order the stamp reads them.
	names : List(Str)
	names = ["index.html", "app.wasm"].concat(ReportAssets.runtime_files.map(|file| file.name))

	runtime_url : Str -> Str
	runtime_url = |name| "https://github.com/lukewilliamboswell/roc-signals/releases/download/${ReportAssets.signals_version}/${name}"

	## Refuse an app whose platform is not the release the runtime files come from.
	check_platform : Str -> Try({}, [SignalsReleaseMismatch(Str)])
	check_platform = |app_source|
		match Str.split_on(app_source, "platform \"") {
			[_, rest] => match Str.split_on(rest, "\"") {
				[url, ..] if Script.starts_with(url, ReportAssets.runtime_url("")) and Script.ends_with(url, ".tar.zst") => Ok({})
				[url, ..] => Err(SignalsReleaseMismatch(url))
				_ => Err(SignalsReleaseMismatch("no platform URL"))
			}
			_ => Err(SignalsReleaseMismatch("no platform URL"))
		}

	## A checkout with CRLF line endings must give the same page as one without.
	normalized : Str, List(U8) -> List(U8)
	normalized = |name, bytes| if (name == "index.html") bytes.drop_if(|byte| byte == 13) else bytes

	stamp : Str -> Str
	stamp = |digest| "report app ${Str.from_utf8_lossy(digest.to_utf8().take_first(16))}\n"

	## The names of the files whose committed bytes differ from the rebuilt ones.
	stale : List({ name : Str, built : List(U8), committed : Try(List(U8), [Missing]) }) -> List(Str)
	stale = |files| files.keep_if(|file| file.committed != Ok(file.built)).map(|file| file.name)
}

## check_platform accepts the bundle of the release the runtime files come from.
expect ReportAssets.check_platform("app [main] { pf: platform \"${ReportAssets.runtime_url("J6Dq.tar.zst")}\" }\n") == Ok({})

## check_platform refuses another release.
expect {
	url = "https://github.com/lukewilliamboswell/roc-signals/releases/download/0.9.0/J6Dq.tar.zst"
	ReportAssets.check_platform("app [main] { pf: platform \"${url}\" }\n") == Err(SignalsReleaseMismatch(url))
}

## check_platform refuses a sibling checkout.
expect ReportAssets.check_platform("app [main] { pf: platform \"../../../roc-signals/platform/main.roc\" }\n").is_err()

## normalized drops carriage returns from the page and from nothing else.
expect ReportAssets.normalized("index.html", [97, 13, 10]) == [97, 10] and ReportAssets.normalized("app.wasm", [97, 13, 10]) == [97, 13, 10]

## stale names a file that changed and a file that is not committed.
expect ReportAssets.stale([
	{ name: "same", built: [1], committed: Ok([1]) },
	{ name: "old", built: [1], committed: Ok([2]) },
	{ name: "new", built: [1], committed: Err(Missing) },
]) == ["old", "new"]
