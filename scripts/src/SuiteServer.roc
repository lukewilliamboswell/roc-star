import cli.Cmd
import cli.Duration
import cli.OsStr
import cli.Tcp
import Project

## A running `TARGET suite --serve` process, and requests to its API.
SuiteServer := { child : Cmd.Child, port : U16, token : Str }.{

	## Run the suite and return once the server has printed its URL. The child
	## ends with the returned value.
	start! = |program, args, cwd| {
		child = Cmd.new(program).args(args).cwd(cwd).stdout(Pipe).stderr(MergeWithStdout).manage_tree(Bool.True).spawn!().map_err(|err| SuiteServerFailed(err))?
		var $printed = ""
		while Bool.True {
			chunk = match child.read!(Duration.seconds(120)).map_err(|err| SuiteServerSaidNoUrl(Str.inspect(err), $printed))? {
				Stdout(bytes) => bytes
				Stderr(bytes) => bytes
			}
			$printed = $printed.concat(Str.from_utf8_lossy(chunk))
			match address($printed) {
				Ok(found) => return Ok(SuiteServer.{ child, port: found.port, token: found.token })
				Err(_) => {}
			}
		}
	}

	get! = |self, path| request!(self, "GET", path, "")

	post! = |self, path, body| request!(self, "POST", path, body)

	## `get!` with another token, or with none, and with another `Host`.
	request_as! = |self, token, host, path| send!(self.port, token, host, "GET", path, "")

	## Stop the suite and the server it started. The server is in a process
	## group of its own on Linux and macOS, so there the suite must end it.
	stop! = |self|
		if Project.host_target!()? == X64Mingw {
			self.child.close!()
		} else {
			Cmd.call!("kill", ["-TERM", OsStr.from_str(self.child.pid().to_str())])?
			_ = self.child.wait!()?
			Ok({})
		}

	## Kill the suite's own process, which can then end nothing itself.
	kill! = |self| {
		pid = OsStr.from_str(self.child.pid().to_str())
		if Project.host_target!()? == X64Mingw {
			_ = Cmd.new("taskkill").args(["/F", "/PID", pid]).run!()?
		} else {
			Cmd.call!("kill", ["-KILL", pid])?
		}
		Ok({})
	}
}

## `http://127.0.0.1:PORT/#/suite?token=TOKEN`, once the whole line is there.
address = |printed| {
	(_, rest) = split_once(printed, "http://127.0.0.1:")?
	(url, _) = split_once(rest, "\n")?
	(port, _) = split_once(url, "/")?
	(_, token) = split_once(url, "token=")?
	Ok({ port: U16.from_str(port)?, token: Str.from_utf8_lossy(token.to_utf8().take_first(32)) })
}

split_once : Str, Str -> Try((Str, Str), [NotPrintedYet])
split_once = |text, separator|
	match Str.split_on(text, separator) {
		[first, second, .. as rest] => Ok((first, Str.join_with([second].concat(rest), separator)))
		_ => Err(NotPrintedYet)
	}

## The status and body of one request, on a connection of its own.
request! = |server, method, path, body| send!(server.port, Ok(server.token), own_host(server.port), method, path, body)

own_host = |port| "127.0.0.1:${port.to_str()}"

send! = |port, token, host, method, path, body| {
	conn = Tcp.connect!("127.0.0.1", port, { connect_timeout: Duration.seconds(10), io_timeout: Duration.seconds(30) })?
	proof = match token {
		Ok(text) => ["X-Roc-Star-Token: ${text}"]
		Err(_) => []
	}
	head = Str.join_with(
		["${method} ${path} HTTP/1.1", "Host: ${host}"].concat(proof).concat(
			["Content-Length: ${body.to_utf8().len().to_str()}", "Connection: close", "", ""],
		),
		"\r\n",
	)
	conn.write_bytes!(head.concat(body).to_utf8())?
	var $reply = []
	var $open = Bool.True
	while $open {
		match conn.read_up_to!(65536) {
			Ok(bytes) => {
				$reply = $reply.concat(bytes)
			}
			Err(EndOfInput) => {
				$open = Bool.False
			}
			Err(err) => return Err(SuiteServerReadFailed(Str.inspect(err)))
		}
	}
	text = Str.from_utf8_lossy($reply)
	(header, content) = split_once(text, "\r\n\r\n").map_err(|_| SuiteServerReply(text))?
	status = match Str.split_on(header, " ") {
		[_, code, ..] => U16.from_str(code).map_err(|_| SuiteServerReply(text))?
		_ => return Err(SuiteServerReply(text))
	}
	Ok({ status, body: content })
}

expect address("serving x at\n  http://127.0.0.1:8123/#/suite?token=0123456789abcdef0123456789abcdef\n") == Ok({ port: 8123, token: "0123456789abcdef0123456789abcdef" })

## A URL that has not arrived whole is not used.
expect address("  http://127.0.0.1:8123/#/suite?token=0123") == Err(NotPrintedYet)
