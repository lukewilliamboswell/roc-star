// How libFuzzer starts other programs: its own workers for -jobs and -fork, and
// the steps of -merge, -minimize_crash and -cleanse_crash.
//
// Upstream joins the arguments with spaces and gives the line to a shell. That
// breaks a path or a target name with a space in it, and cmd.exe cannot run a
// program without an .exe suffix. These start the program directly and pass the
// arguments as they are. The build renames the upstream functions, so the
// engine's calls arrive here; see `build_libfuzzer!` in
// scripts/build_platform.roc.
#include "FuzzerCommand.h"
#include "FuzzerIO.h"
#include "FuzzerUtil.h"
#include <fstream>
#include <mutex>
#include <set>
#include <stdlib.h>
#include <string>
#include <vector>
#if defined(_WIN32)
#include <windows.h>
#else
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <crt_externs.h>
#include <mach-o/dyld.h>
#endif
extern "C" char **environ;
#endif

namespace fuzzer {
#if defined(_WIN32)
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

int RunToEnd(const Command &Cmd) {
  return Run(Cmd, nullptr, nullptr, nullptr);
}

int RunAndRead(const Command &Cmd, std::string *Output) {
  HANDLE Read = nullptr, Write = nullptr;
  if (!CreatePipe(&Read, &Write, nullptr, 0))
    return 1;
  int ExitCode = Run(Cmd, Write, Output, Read);
  CloseHandle(Read);
  return ExitCode;
}

} // namespace
#else
namespace {

// The file to start. `argv[0]` may be a name found on the PATH, so the engine's
// own name means this very file.
std::string Program(const std::string &Name) {
  char Path[4096];
#if defined(__APPLE__)
  const char *Own = (*_NSGetArgv())[0];
  uint32_t Size = sizeof(Path);
  if (Own && Name == Own && _NSGetExecutablePath(Path, &Size) == 0)
    return Path;
#else
  if (program_invocation_name && Name == program_invocation_name) {
    ssize_t Length = readlink("/proc/self/exe", Path, sizeof(Path));
    if (Length > 0 && (size_t)Length < sizeof(Path))
      return std::string(Path, Length);
  }
#endif
  return Name;
}

// While a worker runs, this process ignores SIGINT and SIGQUIT, as the C
// library's `system` does: they are for the workers. Workers run at once, so
// the first one in saves the handlers and the last one out restores them.
std::mutex SignalMutex;
int Waiting = 0;
struct sigaction OldInterrupt, OldQuit;

void IgnoreInterrupts() {
  std::lock_guard<std::mutex> Lock(SignalMutex);
  if (Waiting++ > 0)
    return;
  struct sigaction Ignore;
  memset(&Ignore, 0, sizeof(Ignore));
  Ignore.sa_handler = SIG_IGN;
  sigaction(SIGINT, &Ignore, &OldInterrupt);
  sigaction(SIGQUIT, &Ignore, &OldQuit);
}

void RestoreInterrupts() {
  std::lock_guard<std::mutex> Lock(SignalMutex);
  if (--Waiting > 0)
    return;
  sigaction(SIGINT, &OldInterrupt, nullptr);
  sigaction(SIGQUIT, &OldQuit, nullptr);
}

// Run the command to its end. Its output goes to `Out` if that is given, else
// to the command's own file, else where this process writes. The exit status,
// 128 and the signal's number for a program that a signal ended, or 127, with a
// message, when it cannot be started.
int Run(const Command &Cmd, int Out, std::string *Captured, int Read) {
  const auto &Args = Cmd.getArguments();
  std::string Path = Program(Args[0]);
  std::vector<char *> Argv;
  for (auto &Arg : Args)
    Argv.push_back(const_cast<char *>(Arg.c_str()));
  Argv.push_back(nullptr);

  posix_spawn_file_actions_t Files;
  posix_spawnattr_t Attributes;
  if (posix_spawn_file_actions_init(&Files))
    return 127;
  if (posix_spawnattr_init(&Attributes)) {
    posix_spawn_file_actions_destroy(&Files);
    return 127;
  }
  int Error = 0;
  // The new process opens the log itself, so no other worker inherits it.
  if (Out >= 0)
    Error = posix_spawn_file_actions_adddup2(&Files, Out, 1);
  else if (Cmd.hasOutputFile())
    Error = posix_spawn_file_actions_addopen(&Files, 1, Cmd.getOutputFile().c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0666);
  if (!Error && Cmd.isOutAndErrCombined())
    Error = posix_spawn_file_actions_adddup2(&Files, 1, 2);

  // As upstream, a command whose output is read leaves the signals alone:
  // Ctrl-C then stops this process too.
  bool Shield = Read < 0;
  sigset_t Child, OldMask;
  sigemptyset(&Child);
  sigaddset(&Child, SIGCHLD);
  if (Shield) {
    pthread_sigmask(SIG_BLOCK, &Child, &OldMask);
    IgnoreInterrupts();
    // The workers must still stop at Ctrl-C, unless this process was started
    // to ignore it.
    sigset_t Defaults;
    sigemptyset(&Defaults);
    if (OldInterrupt.sa_handler != SIG_IGN)
      sigaddset(&Defaults, SIGINT);
    if (OldQuit.sa_handler != SIG_IGN)
      sigaddset(&Defaults, SIGQUIT);
    posix_spawnattr_setsigdefault(&Attributes, &Defaults);
    posix_spawnattr_setsigmask(&Attributes, &OldMask);
    posix_spawnattr_setflags(&Attributes, POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK);
  }

  pid_t Pid = -1;
  if (!Error)
    Error = posix_spawnp(&Pid, Path.c_str(), &Files, &Attributes, Argv.data(), environ);
  posix_spawnattr_destroy(&Attributes);
  posix_spawn_file_actions_destroy(&Files);
  // The new process now holds the only end that writes.
  if (Out >= 0)
    close(Out);

  int ExitCode = 127;
  if (Error) {
    Printf("ERROR: libFuzzer cannot start %s: %s\n", Args[0].c_str(), strerror(Error));
  } else {
    char Buffer[4096];
    while (Read >= 0) {
      ssize_t Got = read(Read, Buffer, sizeof(Buffer));
      if (Got < 0 && errno == EINTR)
        continue;
      if (Got <= 0)
        break;
      if (Captured)
        Captured->append(Buffer, Got);
    }
    int Status = 0;
    pid_t Done;
    do
      Done = waitpid(Pid, &Status, 0);
    while (Done == -1 && errno == EINTR);
    if (Done == Pid)
      ExitCode = WIFEXITED(Status) ? WEXITSTATUS(Status) : 128 + WTERMSIG(Status);
  }
  if (Shield) {
    RestoreInterrupts();
    pthread_sigmask(SIG_SETMASK, &OldMask, nullptr);
  }
  return ExitCode;
}

int RunToEnd(const Command &Cmd) { return Run(Cmd, -1, nullptr, -1); }

int RunAndRead(const Command &Cmd, std::string *Output) {
  int Ends[2];
  if (pipe(Ends))
    return 127;
  // Another worker must not keep the pipe open.
  fcntl(Ends[0], F_SETFD, FD_CLOEXEC);
  fcntl(Ends[1], F_SETFD, FD_CLOEXEC);
  int ExitCode = Run(Cmd, Ends[1], Output, Ends[0]);
  close(Ends[0]);
  return ExitCode;
}

} // namespace
#endif

namespace {

// The merges, by control file, that did not get through their inputs.
std::mutex MergeMutex;
std::set<std::string> UnfinishedMerges;

// The engine repeats a merge step until one exits 0 or it runs out of attempts,
// then reports what it has and exits 0 itself. A step may fail at an input that
// crashes, which counts as processed. What says that the merge is one is that
// the steps recorded every input, whatever they exited with.
bool ProcessedEveryInput(const std::string &ControlFile) {
  std::ifstream File(ControlFile);
  std::string Line;
  size_t Files = 0;
  if (!std::getline(File, Line) || (Files = strtoull(Line.c_str(), nullptr, 10)) == 0)
    return false;
  // The size of the first corpus, then every name.
  for (size_t I = 0; I <= Files; I++)
    std::getline(File, Line);
  const std::string Started = "STARTED ";
  size_t Next = 0;
  while (std::getline(File, Line))
    if (Line.compare(0, Started.size(), Started) == 0)
      Next = strtoull(Line.c_str() + Started.size(), nullptr, 10) + 1;
  return Next == Files;
}

void FailUnfinishedMerge() {
  if (UnfinishedMerges.empty())
    return;
  Printf("ERROR: the merge is incomplete: its worker stopped before it had read every input\n");
  _Exit(1);
}

void NoteMergeStep(const std::string &ControlFile) {
  std::lock_guard<std::mutex> Lock(MergeMutex);
  static bool Registered = false;
  if (!Registered)
    Registered = atexit(FailUnfinishedMerge) == 0;
  if (ProcessedEveryInput(ControlFile))
    UnfinishedMerges.erase(ControlFile);
  else
    UnfinishedMerges.insert(ControlFile);
}

} // namespace

int ExecuteCommand(const Command &Cmd) {
  int ExitCode = RunToEnd(Cmd);
  if (Cmd.hasFlag("merge_inner"))
    NoteMergeStep(Cmd.getFlagValue("merge_control_file"));
  return ExitCode;
}

bool ExecuteCommand(const Command &Cmd, std::string *CmdOutput) {
  return RunAndRead(Cmd, CmdOutput) == 0;
}

} // namespace fuzzer
