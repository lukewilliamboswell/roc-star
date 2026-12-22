// How libFuzzer starts other programs on Windows: its own workers for -jobs
// and -fork, and the steps of -merge, -minimize_crash and -cleanse_crash.
//
// Upstream joins the arguments with spaces and gives the line to cmd.exe, which
// cannot run a program without an .exe suffix, or keep a path or a target name
// with a space in one piece. These start the program directly, with every
// argument quoted. The build renames the upstream functions, so the engine's
// calls arrive here; see `build_libfuzzer!` in scripts/build_platform.roc.
#include "FuzzerCommand.h"
#include "FuzzerIO.h"
#include "FuzzerUtil.h"
#include <stdlib.h>
#include <string>
#include <windows.h>

namespace fuzzer {
namespace {

// The host makes the arguments UTF-8. A path the engine got from the system is
// in the process's code page, which is another one on an old Windows.
std::wstring Wide(const std::string &Text) {
  for (UINT Page : {(UINT)CP_UTF8, (UINT)CP_ACP}) {
    DWORD Flags = Page == CP_UTF8 ? MB_ERR_INVALID_CHARS : 0;
    int Length = MultiByteToWideChar(Page, Flags, Text.data(), (int)Text.size(), nullptr, 0);
    if (Length <= 0)
      continue;
    std::wstring Result(Length, L'\0');
    MultiByteToWideChar(Page, Flags, Text.data(), (int)Text.size(), &Result[0], Length);
    return Result;
  }
  return std::wstring();
}

// One argument as the C runtime of the new process reads it back.
std::wstring Quoted(const std::wstring &Arg) {
  std::wstring Result = L"\"";
  size_t Backslashes = 0;
  for (wchar_t C : Arg) {
    if (C == L'\\') {
      ++Backslashes;
      continue;
    }
    // Backslashes are literal except before a quote.
    Result.append(C == L'"' ? Backslashes * 2 + 1 : Backslashes, L'\\');
    Backslashes = 0;
    Result += C;
  }
  Result.append(Backslashes * 2, L'\\');
  return Result + L"\"";
}

// The file to start. `argv[0]` may lack the suffix or the directory that this
// program was found with, so the engine's own name means this very file.
std::wstring Program(const std::string &Name) {
  if (__argc > 0 && __argv && Name == __argv[0]) {
    std::wstring Path(32768, L'\0');
    DWORD Length = GetModuleFileNameW(nullptr, &Path[0], (DWORD)Path.size());
    if (Length > 0 && Length < Path.size()) {
      Path.resize(Length);
      return Path;
    }
  }
  return Wide(Name);
}

// A copy of a handle that the new process may inherit; null if there is none.
HANDLE Inheritable(HANDLE From) {
  HANDLE Copy = nullptr;
  if (!From || From == INVALID_HANDLE_VALUE ||
      !DuplicateHandle(GetCurrentProcess(), From, GetCurrentProcess(), &Copy, 0,
                       TRUE, DUPLICATE_SAME_ACCESS))
    return nullptr;
  return Copy;
}

// Run the command to its end. Its output goes to `Out` if that is given, else
// to the command's own file, else where this process writes. Nonzero, with a
// message, when it cannot be started.
int Run(const Command &Cmd, HANDLE Out, std::string *Captured, HANDLE Read) {
  const auto &Args = Cmd.getArguments();
  std::wstring Path = Program(Args[0]);
  // The first argument has no escapes; a file name holds no quote.
  std::wstring Line = L"\"" + Wide(Args[0]) + L"\"";
  for (size_t I = 1; I < Args.size(); I++)
    Line += L" " + Quoted(Wide(Args[I]));

  HANDLE File = INVALID_HANDLE_VALUE;
  DWORD Error = 0;
  if (!Out && Cmd.hasOutputFile()) {
    File = CreateFileW(Wide(Cmd.getOutputFile()).c_str(), GENERIC_WRITE,
                       FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                       nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (File == INVALID_HANDLE_VALUE)
      Error = GetLastError();
    Out = File;
  }

  PROCESS_INFORMATION Process = {};
  if (!Error) {
    HANDLE Std[3];
    Std[0] = Inheritable(GetStdHandle(STD_INPUT_HANDLE));
    HANDLE Output = Out ? Out : GetStdHandle(STD_OUTPUT_HANDLE);
    Std[1] = Inheritable(Output);
    Std[2] = Inheritable(Cmd.isOutAndErrCombined() ? Output : GetStdHandle(STD_ERROR_HANDLE));
    // Workers start from several threads at once: name the handles each may
    // inherit, so that none keeps another's log or pipe open.
    HANDLE List[3];
    DWORD Count = 0;
    for (HANDLE H : Std)
      if (H)
        List[Count++] = H;
    STARTUPINFOEXW Startup = {};
    Startup.StartupInfo.cb = sizeof(Startup);
    Startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    Startup.StartupInfo.hStdInput = Std[0];
    Startup.StartupInfo.hStdOutput = Std[1];
    Startup.StartupInfo.hStdError = Std[2];
    SIZE_T Size = 0;
    InitializeProcThreadAttributeList(nullptr, 1, 0, &Size);
    auto *Attributes = (LPPROC_THREAD_ATTRIBUTE_LIST)malloc(Size);
    bool Ready = Attributes && InitializeProcThreadAttributeList(Attributes, 1, 0, &Size);
    if (!Ready || (Count && !UpdateProcThreadAttribute(Attributes, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, List, Count * sizeof(HANDLE), nullptr, nullptr)))
      Error = GetLastError();
    Startup.lpAttributeList = Attributes;
    if (!Error && !CreateProcessW(Path.c_str(), &Line[0], nullptr, nullptr, Count > 0, EXTENDED_STARTUPINFO_PRESENT, nullptr, nullptr, &Startup.StartupInfo, &Process))
      Error = GetLastError();
    if (Ready)
      DeleteProcThreadAttributeList(Attributes);
    free(Attributes);
    for (HANDLE H : Std)
      if (H)
        CloseHandle(H);
  }
  if (File != INVALID_HANDLE_VALUE)
    CloseHandle(File);
  else if (Read)
    // The new process now holds the only end that writes.
    CloseHandle(Out);
  if (Error) {
    Printf("ERROR: libFuzzer cannot start %s (Windows error %lu)\n", Args[0].c_str(), Error);
    return 1;
  }
  if (Read) {
    char Buffer[4096];
    DWORD Got;
    while (ReadFile(Read, Buffer, sizeof(Buffer), &Got, nullptr) && Got > 0)
      if (Captured)
        Captured->append(Buffer, Got);
  }
  DWORD ExitCode = 1;
  if (WaitForSingleObject(Process.hProcess, INFINITE) != WAIT_OBJECT_0 ||
      !GetExitCodeProcess(Process.hProcess, &ExitCode))
    ExitCode = 1;
  CloseHandle(Process.hThread);
  CloseHandle(Process.hProcess);
  return (int)ExitCode;
}

} // namespace

int ExecuteCommand(const Command &Cmd) {
  return Run(Cmd, nullptr, nullptr, nullptr);
}

bool ExecuteCommand(const Command &Cmd, std::string *CmdOutput) {
  HANDLE Read = nullptr, Write = nullptr;
  if (!CreatePipe(&Read, &Write, nullptr, 0))
    return false;
  int ExitCode = Run(Cmd, Write, CmdOutput, Read);
  CloseHandle(Read);
  return ExitCode == 0;
}

} // namespace fuzzer
