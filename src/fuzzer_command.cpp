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
#include <atomic>
#include <condition_variable>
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
#include <signal.h>
#include <spawn.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <crt_externs.h>
#include <mach-o/dyld.h>
#endif
extern "C" char **environ;
#endif

namespace fuzzer {
namespace {

// What became of a program that was to run.
enum class Outcome { Ended, Interrupted, NotStarted };

// FuzzingOptions::InterruptExitCode: how a worker of the engine ends at Ctrl-C.
const int InterruptExitCode = 72;

// Set when this process is told to stop while it waits for a worker.
std::atomic<bool> InterruptedWhileWaiting{false};

#if defined(_WIN32)
using WorkerId = HANDLE;
void Interrupt(WorkerId Worker) { TerminateProcess(Worker, InterruptExitCode); }
#else
using WorkerId = pid_t;
void Interrupt(WorkerId Worker) { kill(Worker, SIGINT); }
#endif

// The workers that run. A signal handler reads this, so it takes no lock.
std::atomic<WorkerId> Workers[1024];

void InterruptWorkers() {
  for (auto &Slot : Workers)
    if (WorkerId Worker = Slot)
      Interrupt(Worker);
}

// Guarded by the lock: the calls that wait for a worker, and the code to exit
// with once the run is to stop.
std::mutex RunMutex;
std::condition_variable WorkerEnded;
int Running = 0;
std::atomic<int> StopCode{0};

// A worker that starts while the run stops is stopped with the others.
void AddWorker(WorkerId Worker) {
  for (auto &Slot : Workers) {
    WorkerId Free{};
    if (Slot.compare_exchange_strong(Free, Worker))
      break;
  }
  if (StopCode || InterruptedWhileWaiting)
    Interrupt(Worker);
}

// To be called while the system still keeps the id for this worker.
void RemoveWorker(WorkerId Worker) {
  for (auto &Slot : Workers) {
    WorkerId Same = Worker;
    if (Slot.compare_exchange_strong(Same, WorkerId{}))
      return;
  }
}

} // namespace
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

std::wstring OwnPath() {
  std::wstring Path(32768, L'\0');
  DWORD Length = GetModuleFileNameW(nullptr, &Path[0], (DWORD)Path.size());
  Path.resize(Length < Path.size() ? Length : 0);
  return Path;
}

// Which file is at a path: volume, then file index. Zeros if there is none.
struct Identity {
  DWORD Parts[3] = {};
  explicit Identity(const std::wstring &Path) {
    HANDLE File = CreateFileW(Path.c_str(), 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr, OPEN_EXISTING, 0, nullptr);
    if (File == INVALID_HANDLE_VALUE)
      return;
    BY_HANDLE_FILE_INFORMATION Info;
    if (GetFileInformationByHandle(File, &Info)) {
      Parts[0] = Info.dwVolumeSerialNumber;
      Parts[1] = Info.nFileIndexHigh;
      Parts[2] = Info.nFileIndexLow;
    }
    CloseHandle(File);
  }
  bool operator==(const Identity &Other) const {
    return memcmp(Parts, Other.Parts, sizeof(Parts)) == 0;
  }
};
const std::wstring Own = OwnPath();
const Identity OwnAtStart(Own);

// The file to start. `argv[0]` may lack the suffix or the directory that this
// program was found with, so the engine's own name means this very file.
// Windows refuses to overwrite it while it runs but lets it be renamed, and a
// different build may then be at its path. Empty if so.
std::wstring Program(const std::string &Name) {
  if (__argc < 1 || !__argv || Name != __argv[0] || Own.empty())
    return Wide(Name);
  return Identity(Own) == OwnAtStart ? Own : std::wstring();
}

// While a worker runs, Ctrl-C and Ctrl-Break are for the worker. This process
// notes them, and stops when the worker has; see `Supervise`.
BOOL WINAPI NoteInterrupt(DWORD Event) {
  if (Event != CTRL_C_EVENT && Event != CTRL_BREAK_EVENT)
    return FALSE;
  InterruptedWhileWaiting = true;
  return TRUE;
}
void HoldInterrupts() { SetConsoleCtrlHandler(NoteInterrupt, TRUE); }
void RestoreInterrupts() { SetConsoleCtrlHandler(NoteInterrupt, FALSE); }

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
// to the command's own file, else where this process writes. A command that
// cannot be started leaves a message.
int Run(const Command &Cmd, HANDLE Out, std::string *Captured, HANDLE Read, Outcome &How) {
  How = Outcome::NotStarted;
  const auto &Args = Cmd.getArguments();
  std::wstring Path = Program(Args[0]);
  if (Path.empty()) {
    if (Read)
      CloseHandle(Out);
    Printf("ERROR: libFuzzer: %s was replaced while it ran; start the run again\n", Args[0].c_str());
    return 1;
  }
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
    if (File == INVALID_HANDLE_VALUE) {
      Printf("ERROR: libFuzzer cannot write %s (Windows error %lu)\n", Cmd.getOutputFile().c_str(), GetLastError());
      return 1;
    }
    Out = File;
  }

  HoldInterrupts();
  PROCESS_INFORMATION Process = {};
  {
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
    RestoreInterrupts();
    Printf("ERROR: libFuzzer cannot start %s (Windows error %lu)\n", Args[0].c_str(), Error);
    return 1;
  }
  AddWorker(Process.hProcess);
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
  RemoveWorker(Process.hProcess);
  CloseHandle(Process.hThread);
  CloseHandle(Process.hProcess);
  RestoreInterrupts();
  How = ExitCode == (DWORD)InterruptExitCode || ExitCode == (DWORD)STATUS_CONTROL_C_EXIT ? Outcome::Interrupted : Outcome::Ended;
  return (int)ExitCode;
}

int RunToEnd(const Command &Cmd, Outcome &How) {
  return Run(Cmd, nullptr, nullptr, nullptr, How);
}

int RunAndRead(const Command &Cmd, std::string *Output, Outcome &How) {
  HANDLE Read = nullptr, Write = nullptr;
  How = Outcome::NotStarted;
  if (!CreatePipe(&Read, &Write, nullptr, 0)) {
    Printf("ERROR: libFuzzer cannot make a pipe (Windows error %lu)\n", GetLastError());
    return 1;
  }
  int ExitCode = Run(Cmd, Write, Output, Read, How);
  CloseHandle(Read);
  return ExitCode;
}

} // namespace
#else
namespace {

#if defined(__APPLE__)
std::string OwnPath() {
  char Path[4096];
  uint32_t Size = sizeof(Path);
  return _NSGetExecutablePath(Path, &Size) == 0 ? Path : "";
}

// Which file is at a path, and that it was not written since.
struct Identity {
  dev_t Device = 0;
  ino_t Inode = 0;
  off_t Size = 0;
  struct timespec Written = {};
  explicit Identity(const std::string &Path) {
    struct stat Info;
    if (stat(Path.c_str(), &Info))
      return;
    Device = Info.st_dev;
    Inode = Info.st_ino;
    Size = Info.st_size;
    Written = Info.st_mtimespec;
  }
  bool operator==(const Identity &Other) const {
    return Device == Other.Device && Inode == Other.Inode && Size == Other.Size &&
           Written.tv_sec == Other.Written.tv_sec && Written.tv_nsec == Other.Written.tv_nsec;
  }
};
const std::string Own = OwnPath();
const Identity OwnAtStart(Own);
#endif

// The file to start. `argv[0]` may be a name found on the PATH, so the engine's
// own name means this very file. A rebuild may replace the file during the run.
// Linux has a link that opens the program that runs. macOS has only the path;
// empty if another build is there now.
std::string Program(const std::string &Name) {
#if defined(__APPLE__)
  const char *Called = (*_NSGetArgv())[0];
  if (Called && Name == Called && !Own.empty())
    return Identity(Own) == OwnAtStart ? Own : "";
#else
  if (program_invocation_name && Name == program_invocation_name &&
      access("/proc/self/exe", X_OK) == 0)
    return "/proc/self/exe";
#endif
  return Name;
}

// A descriptor that no new process inherits, and that is not one of the three
// standard ones, which this process may have been started without.
int Private(int Descriptor) {
  if (Descriptor < 0)
    return Descriptor;
  int Moved = fcntl(Descriptor, F_DUPFD_CLOEXEC, 3);
  close(Descriptor);
  return Moved;
}

// While a worker runs, a signal to stop does not end this process at once. It
// is noted and passed on to the workers, which may not have received it, and
// this process stops when they have; see `Supervise`. Workers run at once, so
// the first one in saves the handlers and the last one out restores them.
const int StopSignals[] = {SIGINT, SIGQUIT, SIGTERM};
std::mutex SignalMutex;
int Waiting = 0;
struct sigaction OldActions[3];

void NoteInterrupt(int) {
  int Error = errno;
  InterruptedWhileWaiting = true;
  InterruptWorkers();
  errno = Error;
}

void HoldInterrupts() {
  std::lock_guard<std::mutex> Lock(SignalMutex);
  if (Waiting++ > 0)
    return;
  struct sigaction Note;
  memset(&Note, 0, sizeof(Note));
  Note.sa_handler = NoteInterrupt;
  Note.sa_flags = SA_RESTART;
  for (int I = 0; I < 3; I++) {
    // A process that was started to ignore a signal goes on ignoring it, and
    // its workers inherit that.
    sigaction(StopSignals[I], nullptr, &OldActions[I]);
    if (OldActions[I].sa_handler != SIG_IGN)
      sigaction(StopSignals[I], &Note, nullptr);
  }
}

void RestoreInterrupts() {
  std::lock_guard<std::mutex> Lock(SignalMutex);
  if (--Waiting > 0)
    return;
  for (int I = 0; I < 3; I++)
    sigaction(StopSignals[I], &OldActions[I], nullptr);
}

// Run the command to its end. Its output goes to `Out` if that is given, else
// to the command's own file, else where this process writes. The exit status,
// 128 and the signal's number for a program that a signal ended, or 127, with a
// message, when it cannot be started. `Out` is closed.
int Run(const Command &Cmd, int Out, std::string *Captured, int Read, Outcome &How) {
  How = Outcome::NotStarted;
  const auto &Args = Cmd.getArguments();
  std::string Path = Program(Args[0]);
  if (Path.empty()) {
    if (Out >= 0)
      close(Out);
    Printf("ERROR: libFuzzer: %s was replaced while it ran; start the run again\n", Args[0].c_str());
    return 127;
  }
  if (Out < 0 && Cmd.hasOutputFile()) {
    Out = Private(open(Cmd.getOutputFile().c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0666));
    if (Out < 0) {
      Printf("ERROR: libFuzzer cannot write %s: %s\n", Cmd.getOutputFile().c_str(), strerror(errno));
      return 127;
    }
  }
  std::vector<char *> Argv;
  for (auto &Arg : Args)
    Argv.push_back(const_cast<char *>(Arg.c_str()));
  Argv.push_back(nullptr);

  posix_spawn_file_actions_t Files;
  // This fails only for want of memory.
  if (posix_spawn_file_actions_init(&Files)) {
    Printf("ERROR: libFuzzer cannot start %s: out of memory\n", Args[0].c_str());
    if (Out >= 0)
      close(Out);
    return 127;
  }
  int Error = 0;
  if (Out >= 0)
    Error = posix_spawn_file_actions_adddup2(&Files, Out, 1);
  if (!Error && Cmd.isOutAndErrCombined())
    Error = posix_spawn_file_actions_adddup2(&Files, 1, 2);

  HoldInterrupts();
  pid_t Pid = -1;
  if (!Error)
    Error = posix_spawnp(&Pid, Path.c_str(), &Files, nullptr, Argv.data(), environ);
  posix_spawn_file_actions_destroy(&Files);
  // The new process now holds the only end that writes.
  if (Out >= 0)
    close(Out);

  int ExitCode = 127;
  if (Error) {
    Printf("ERROR: libFuzzer cannot start %s: %s\n", Args[0].c_str(), strerror(Error));
  } else {
    AddWorker(Pid);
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
    siginfo_t Ended;
    while (waitid(P_PID, (id_t)Pid, &Ended, WEXITED | WNOWAIT) == -1 && errno == EINTR) {
    }
    RemoveWorker(Pid);
    int Status = 0;
    pid_t Done;
    do
      Done = waitpid(Pid, &Status, 0);
    while (Done == -1 && errno == EINTR);
    How = Outcome::Ended;
    if (Done == Pid) {
      ExitCode = WIFEXITED(Status) ? WEXITSTATUS(Status) : 128 + WTERMSIG(Status);
      int Signal = WIFSIGNALED(Status) ? WTERMSIG(Status) : 0;
      if (ExitCode == InterruptExitCode || Signal == SIGINT || Signal == SIGQUIT || Signal == SIGTERM)
        How = Outcome::Interrupted;
    }
  }
  RestoreInterrupts();
  return ExitCode;
}

int RunToEnd(const Command &Cmd, Outcome &How) {
  return Run(Cmd, -1, nullptr, -1, How);
}

int RunAndRead(const Command &Cmd, std::string *Output, Outcome &How) {
  int Ends[2] = {-1, -1};
  How = Outcome::NotStarted;
  if (pipe(Ends) || (Ends[0] = Private(Ends[0])) < 0 || (Ends[1] = Private(Ends[1])) < 0) {
    Printf("ERROR: libFuzzer cannot make a pipe: %s\n", strerror(errno));
    return 127;
  }
  int ExitCode = Run(Cmd, Ends[1], Output, Ends[0], How);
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

namespace {

// The engine reads any nonzero exit of a worker as "this input crashes". That
// is wrong for a worker that was interrupted or never ran: a merge would drop
// the input, -cleanse_crash would keep a byte that does not crash, and -jobs
// would start the next job. So such a worker ends the run, here.
std::string ForkDirectory() { return TempPath("FuzzWithFork", ".dir"); }
std::string ForkStopFile() { return DirPlusFile(ForkDirectory(), "STOP"); }
std::string CleanseInput() { return TempPath("CleanseCrashInput", ".repro"); }

// What a step found at the path it writes a result to. -cleanse_crash writes
// after each byte and a worker of -minimize_crash can stop while it writes, so
// a run that is interrupted puts back what was there.
struct Result {
  std::string Path, Old;
  bool Existed = false;
};
Result Unfinished;

void NoteResult(const Command &Cmd) {
  const bool Cleanse = Cmd.hasArgument(CleanseInput());
  if (!Cleanse && !Cmd.hasFlag("minimize_crash_internal_step"))
    return;
  // Between two workers too, for the rest of this process.
  if (Unfinished.Path.empty())
    HoldInterrupts();
  else if (Cleanse)
    return;
  Unfinished.Path = Cmd.getFlagValue("exact_artifact_path");
  Unfinished.Existed = IsFile(Unfinished.Path);
  Unfinished.Old = Unfinished.Existed ? FileToString(Unfinished.Path) : "";
}

// The input that was being read when a merge step was interrupted is not one
// that crashes. The control file may be the user's, to resume from later.
void ForgetInputInProgress(const std::string &ControlFile) {
  std::string Text = FileToString(ControlFile);
  size_t End = Text.find_last_not_of('\n');
  if (End == std::string::npos)
    return;
  size_t Line = Text.rfind('\n', End);
  Line = Line == std::string::npos ? 0 : Line + 1;
  if (Text.compare(Line, 8, "STARTED ") == 0)
    WriteToFile(Text.substr(0, Line), ControlFile);
}

// Stop the workers that still run, so that none is left behind, remove what is
// half done, and end this process without its exit actions.
[[noreturn]] void Stop(std::unique_lock<std::mutex> &Lock) {
  InterruptWorkers();
  WorkerEnded.wait(Lock, [] { return Running == 0; });
  if (Unfinished.Existed)
    WriteToFile(Unfinished.Old, Unfinished.Path);
  else if (!Unfinished.Path.empty())
    RemoveFile(Unfinished.Path);
  RemoveFile(CleanseInput());
  RemoveFile(TempPath("Merge", ".txt"));
  if (IsDirectory(ForkDirectory()))
    RmDirRecursive(ForkDirectory());
  _Exit(StopCode);
}

template <typename Start> int Supervise(const Command &Cmd, Start Run) {
  std::unique_lock<std::mutex> Lock(RunMutex);
  // -fork has its own check of the exit code of the jobs it starts, and joins
  // its threads before it cleans up.
  const bool ForkJob = Cmd.hasArgument("-stop_file=" + ForkStopFile());
  NoteResult(Cmd);
  auto Interrupted = [] {
    if (!StopCode)
      Printf("ERROR: libFuzzer: a worker was interrupted; exiting\n");
    StopCode = InterruptExitCode;
  };
  if (InterruptedWhileWaiting)
    Interrupted();
  int ExitCode = InterruptExitCode;
  if (!StopCode) {
    Running++;
    Lock.unlock();
    Outcome How;
    ExitCode = Run(How);
    Lock.lock();
    Running--;
    WorkerEnded.notify_all();
    if (InterruptedWhileWaiting)
      How = Outcome::Interrupted;
    if (How == Outcome::Interrupted && Cmd.hasFlag("merge_inner"))
      ForgetInputInProgress(Cmd.getFlagValue("merge_control_file"));
    if (How == Outcome::Interrupted)
      Interrupted();
    if (How == Outcome::NotStarted && !StopCode)
      StopCode = 1;
  }
  if (!StopCode)
    return ExitCode;
  if (ForkJob && StopCode == InterruptExitCode)
    return InterruptExitCode;
  Stop(Lock);
}

} // namespace

int ExecuteCommand(const Command &Cmd) {
  int ExitCode = Supervise(Cmd, [&](Outcome &How) { return RunToEnd(Cmd, How); });
  if (Cmd.hasFlag("merge_inner"))
    NoteMergeStep(Cmd.getFlagValue("merge_control_file"));
  return ExitCode;
}

bool ExecuteCommand(const Command &Cmd, std::string *CmdOutput) {
  return Supervise(Cmd, [&](Outcome &How) { return RunAndRead(Cmd, CmdOutput, How); }) == 0;
}

} // namespace fuzzer
