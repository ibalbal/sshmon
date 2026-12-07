//go:build windows

package netd

import (
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"unicode/utf16"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	modKernel32PTY                = windows.NewLazySystemDLL("kernel32.dll")
	procUpdateProcThreadAttribute = modKernel32PTY.NewProc("UpdateProcThreadAttribute")
	procCancelIoEx                = modKernel32PTY.NewProc("CancelIoEx")
)

type windowsPTYHandle struct {
	mu         sync.Mutex
	hPC        windows.Handle
	inFile     *os.File
	outFile    *os.File
	procHandle windows.Handle
	jobHandle  windows.Handle

	hpcClosed sync.Once
	termOnce  sync.Once
	closeOnce sync.Once

	exitDone chan struct{}
	exitCode int
}

func startPTY(cols, rows uint16, termEnv string) (ptyHandle, error) {
	return startPTYWithSpec(cols, rows, ptyLaunchSpec{Term: termEnv})
}

func startPTYWithSpec(cols, rows uint16, spec ptyLaunchSpec) (ptyHandle, error) {
	cleanSpec, envOverrides, err := validatePTYLaunchSpec(spec)
	if err != nil {
		return nil, err
	}
	if cols == 0 {
		cols = 80
	}
	if rows == 0 {
		rows = 24
	}
	if cols > 32767 {
		cols = 32767
	}
	if rows > 32767 {
		rows = 32767
	}

	var ptyInRead, ptyInWrite windows.Handle
	if err := windows.CreatePipe(&ptyInRead, &ptyInWrite, nil, 0); err != nil {
		return nil, fmt.Errorf("create conpty input pipe: %w", err)
	}
	var ptyOutRead, ptyOutWrite windows.Handle
	if err := windows.CreatePipe(&ptyOutRead, &ptyOutWrite, nil, 0); err != nil {
		_ = windows.CloseHandle(ptyInRead)
		_ = windows.CloseHandle(ptyInWrite)
		return nil, fmt.Errorf("create conpty output pipe: %w", err)
	}

	var hPC windows.Handle
	size := windows.Coord{X: int16(cols), Y: int16(rows)}
	if err := windows.CreatePseudoConsole(size, ptyInRead, ptyOutWrite, 0, &hPC); err != nil {
		_ = windows.CloseHandle(ptyInRead)
		_ = windows.CloseHandle(ptyInWrite)
		_ = windows.CloseHandle(ptyOutRead)
		_ = windows.CloseHandle(ptyOutWrite)
		return nil, fmt.Errorf("CreatePseudoConsole: %w", err)
	}

	// ConPTY duplicates the pipe ends it uses; close our copies of the console-side ends
	// immediately so EOF / ERROR_BROKEN_PIPE propagates cleanly when ConPTY closes.
	_ = windows.CloseHandle(ptyInRead)
	_ = windows.CloseHandle(ptyOutWrite)

	attrList, err := windows.NewProcThreadAttributeList(1)
	if err != nil {
		windows.ClosePseudoConsole(hPC)
		_ = windows.CloseHandle(ptyInWrite)
		_ = windows.CloseHandle(ptyOutRead)
		return nil, fmt.Errorf("NewProcThreadAttributeList: %w", err)
	}
	defer attrList.Delete()

	// Pass HPCON directly as uintptr via UpdateProcThreadAttribute so Go's GC never sees a
	// non-pointer Win32 handle stored inside ProcThreadAttributeListContainer.pointers.
	r1, _, callErr := procUpdateProcThreadAttribute.Call(
		uintptr(unsafe.Pointer(attrList.List())),
		0,
		uintptr(windows.PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE),
		uintptr(hPC),
		unsafe.Sizeof(hPC),
		0,
		0,
	)
	if r1 == 0 {
		windows.ClosePseudoConsole(hPC)
		_ = windows.CloseHandle(ptyInWrite)
		_ = windows.CloseHandle(ptyOutRead)
		return nil, fmt.Errorf("UpdateProcThreadAttribute(PSEUDOCONSOLE): %w", callErr)
	}

	// Create a Job Object with KILL_ON_JOB_CLOSE to reliably clean up the entire child process tree.
	var jobHandle windows.Handle
	if job, jerr := windows.CreateJobObject(nil, nil); jerr == nil {
		info := windows.JOBOBJECT_EXTENDED_LIMIT_INFORMATION{
			BasicLimitInformation: windows.JOBOBJECT_BASIC_LIMIT_INFORMATION{
				LimitFlags: windows.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
			},
		}
		if _, serr := windows.SetInformationJobObject(
			job,
			windows.JobObjectExtendedLimitInformation,
			uintptr(unsafe.Pointer(&info)),
			uint32(unsafe.Sizeof(info)),
		); serr == nil {
			jobHandle = job
		} else {
			_ = windows.CloseHandle(job)
		}
	}

	var cmdLine string
	if cleanSpec.Command != "" {
		cmdLine = buildWindowsCommandLine(cleanSpec.Command, cleanSpec.Args)
	} else {
		_, cmdLine = resolveWindowsShell()
	}
	cmdLinePtr, err := windows.UTF16PtrFromString(cmdLine)
	if err != nil {
		if jobHandle != 0 {
			_ = windows.CloseHandle(jobHandle)
		}
		windows.ClosePseudoConsole(hPC)
		_ = windows.CloseHandle(ptyInWrite)
		_ = windows.CloseHandle(ptyOutRead)
		return nil, err
	}

	var workDirPtr *uint16
	if cleanSpec.Cwd != "" {
		p, perr := windows.UTF16PtrFromString(cleanSpec.Cwd)
		if perr != nil {
			if jobHandle != 0 {
				_ = windows.CloseHandle(jobHandle)
			}
			windows.ClosePseudoConsole(hPC)
			_ = windows.CloseHandle(ptyInWrite)
			_ = windows.CloseHandle(ptyOutRead)
			return nil, perr
		}
		workDirPtr = p
	} else if home, herr := os.UserHomeDir(); herr == nil && home != "" {
		if st, serr := os.Stat(home); serr == nil && st.IsDir() {
			if p, perr := windows.UTF16PtrFromString(home); perr == nil {
				workDirPtr = p
			}
		}
	}

	envBlock := encodeWindowsEnvBlock(buildWindowsPTYEnvWithSpec(cleanSpec.Term, envOverrides))
	var envPtr *uint16
	if len(envBlock) > 0 {
		envPtr = &envBlock[0]
	}

	var siEx windows.StartupInfoEx
	siEx.Cb = uint32(unsafe.Sizeof(siEx))
	siEx.ProcThreadAttributeList = attrList.List()
	siEx.Flags = windows.STARTF_USESTDHANDLES

	var pi windows.ProcessInformation
	creationFlags := uint32(windows.EXTENDED_STARTUPINFO_PRESENT | windows.CREATE_UNICODE_ENVIRONMENT | windows.CREATE_SUSPENDED)
	err = windows.CreateProcess(
		nil,
		cmdLinePtr,
		nil,
		nil,
		false,
		creationFlags,
		envPtr,
		workDirPtr,
		&siEx.StartupInfo,
		&pi,
	)
	if err != nil {
		if jobHandle != 0 {
			_ = windows.CloseHandle(jobHandle)
		}
		windows.ClosePseudoConsole(hPC)
		_ = windows.CloseHandle(ptyInWrite)
		_ = windows.CloseHandle(ptyOutRead)
		return nil, fmt.Errorf("CreateProcess(%s): %w", cmdLine, err)
	}

	if jobHandle != 0 {
		if aerr := windows.AssignProcessToJobObject(jobHandle, pi.Process); aerr != nil {
			// On restricted nested-job environments, gracefully fall back to direct process termination.
			_ = windows.CloseHandle(jobHandle)
			jobHandle = 0
		}
	}

	if _, rerr := windows.ResumeThread(pi.Thread); rerr != nil {
		_ = windows.TerminateProcess(pi.Process, 1)
		_ = windows.CloseHandle(pi.Thread)
		_ = windows.CloseHandle(pi.Process)
		if jobHandle != 0 {
			_ = windows.CloseHandle(jobHandle)
		}
		windows.ClosePseudoConsole(hPC)
		_ = windows.CloseHandle(ptyInWrite)
		_ = windows.CloseHandle(ptyOutRead)
		return nil, fmt.Errorf("ResumeThread: %w", rerr)
	}
	_ = windows.CloseHandle(pi.Thread)

	h := &windowsPTYHandle{
		hPC:        hPC,
		inFile:     os.NewFile(uintptr(ptyInWrite), "conpty-in"),
		outFile:    os.NewFile(uintptr(ptyOutRead), "conpty-out"),
		procHandle: pi.Process,
		jobHandle:  jobHandle,
		exitDone:   make(chan struct{}),
	}

	// Background process waiter: captures the exit code as soon as the shell exits and
	// closes the PseudoConsole so ConPTY flushes remaining output and closes the output pipe
	// (preventing a Read()/Wait() deadlock).
	go h.watchProcessExit()

	return h, nil
}

func (h *windowsPTYHandle) watchProcessExit() {
	defer close(h.exitDone)
	_, _ = windows.WaitForSingleObject(h.procHandle, windows.INFINITE)
	var code uint32
	if err := windows.GetExitCodeProcess(h.procHandle, &code); err == nil {
		h.exitCode = int(int32(code))
	} else {
		h.exitCode = 1
	}
	// Closing the PseudoConsole notifies conhost to flush final bytes and close ptyOutWrite.
	h.closePseudoConsole()
}

func (h *windowsPTYHandle) closePseudoConsole() {
	h.hpcClosed.Do(func() {
		h.mu.Lock()
		hpc := h.hPC
		h.hPC = 0
		h.mu.Unlock()
		if hpc != 0 {
			windows.ClosePseudoConsole(hpc)
		}
	})
}

func (h *windowsPTYHandle) Read(p []byte) (int, error) {
	n, err := h.outFile.Read(p)
	if n > 0 {
		return n, nil
	}
	if err != nil {
		if errors.Is(err, io.EOF) ||
			errors.Is(err, os.ErrClosed) ||
			errors.Is(err, windows.ERROR_BROKEN_PIPE) ||
			errors.Is(err, windows.ERROR_PIPE_NOT_CONNECTED) ||
			errors.Is(err, windows.ERROR_OPERATION_ABORTED) {
			return 0, io.EOF
		}
		return 0, err
	}
	return 0, nil
}

func (h *windowsPTYHandle) Write(p []byte) (int, error) {
	return h.inFile.Write(p)
}

func (h *windowsPTYHandle) Resize(cols, rows uint16) error {
	if cols == 0 || rows == 0 {
		return nil
	}
	if cols > 32767 {
		cols = 32767
	}
	if rows > 32767 {
		rows = 32767
	}
	h.mu.Lock()
	hpc := h.hPC
	if hpc == 0 {
		h.mu.Unlock()
		return os.ErrClosed
	}
	err := windows.ResizePseudoConsole(hpc, windows.Coord{X: int16(cols), Y: int16(rows)})
	h.mu.Unlock()
	return err
}

func (h *windowsPTYHandle) RefreshSize(cols, rows uint16) error {
	if cols == 0 || rows == 0 {
		return nil
	}
	return h.Resize(cols, rows)
}

func (h *windowsPTYHandle) Wait() int {
	<-h.exitDone
	return h.exitCode
}

func (h *windowsPTYHandle) Terminate() {
	h.termOnce.Do(func() {
		h.mu.Lock()
		job := h.jobHandle
		h.jobHandle = 0
		proc := h.procHandle
		h.mu.Unlock()

		if job != 0 {
			_ = windows.TerminateJobObject(job, 1)
			_ = windows.CloseHandle(job)
		}
		if proc != 0 {
			_ = windows.TerminateProcess(proc, 1)
		}

		// Close input pipe and cancel any blocked ReadFile on outFile, then close ConPTY
		// asynchronously so ClosePseudoConsole cannot block if no reader is draining.
		_ = h.inFile.Close()
		if fd := h.outFile.Fd(); fd != 0 && fd != ^uintptr(0) {
			_, _, _ = procCancelIoEx.Call(fd, 0)
		}
		go func() {
			h.closePseudoConsole()
			_ = h.outFile.Close()
		}()
	})
}

func (h *windowsPTYHandle) Close() error {
	h.closeOnce.Do(func() {
		_ = h.inFile.Close()
		if fd := h.outFile.Fd(); fd != 0 && fd != ^uintptr(0) {
			_, _, _ = procCancelIoEx.Call(fd, 0)
		}
		_ = h.outFile.Close()
		go h.closePseudoConsole()

		// Release OS handles once the process watcher is done (or after termination).
		go func() {
			<-h.exitDone
			h.mu.Lock()
			job := h.jobHandle
			h.jobHandle = 0
			proc := h.procHandle
			h.procHandle = 0
			h.mu.Unlock()
			if job != 0 {
				_ = windows.CloseHandle(job)
			}
			if proc != 0 {
				_ = windows.CloseHandle(proc)
			}
		}()
	})
	return nil
}

// resolveWindowsShell probes pwsh.exe -> powershell.exe -> cmd.exe (COMSPEC).
func resolveWindowsShell() (exePath string, cmdLine string) {
	if p, err := exec.LookPath("pwsh.exe"); err == nil && p != "" {
		return p, fmt.Sprintf(`"%s" -NoLogo`, p)
	}
	if pf := strings.TrimSpace(os.Getenv("ProgramFiles")); pf != "" {
		for _, sub := range []string{
			filepath.Join(pf, "PowerShell", "7", "pwsh.exe"),
			filepath.Join(pf, "PowerShell", "7-preview", "pwsh.exe"),
		} {
			if st, err := os.Stat(sub); err == nil && !st.IsDir() {
				return sub, fmt.Sprintf(`"%s" -NoLogo`, sub)
			}
		}
	}
	if p, err := exec.LookPath("powershell.exe"); err == nil && p != "" {
		return p, fmt.Sprintf(`"%s" -NoLogo`, p)
	}
	if comspec := strings.TrimSpace(os.Getenv("COMSPEC")); comspec != "" {
		if st, err := os.Stat(comspec); err == nil && !st.IsDir() {
			return comspec, fmt.Sprintf(`"%s"`, comspec)
		}
	}
	if p, err := exec.LookPath("cmd.exe"); err == nil && p != "" {
		return p, fmt.Sprintf(`"%s"`, p)
	}
	return `C:\Windows\System32\cmd.exe`, `"C:\Windows\System32\cmd.exe"`
}

func buildWindowsCommandLine(command string, args []string) string {
	parts := make([]string, 0, 1+len(args))
	parts = append(parts, windows.EscapeArg(command))
	for _, a := range args {
		parts = append(parts, windows.EscapeArg(a))
	}
	return strings.Join(parts, " ")
}

func buildWindowsPTYEnv(term string) []string {
	return buildWindowsPTYEnvWithSpec(term, nil)
}

func buildWindowsPTYEnvWithSpec(term string, overrides []ptyEnvKV) []string {
	base := os.Environ()
	overrideUpper := make(map[string]struct{}, len(overrides))
	effectiveTerm := sanitizeTerm(term)
	for _, kv := range overrides {
		if strings.EqualFold(kv.key, "TERM") {
			effectiveTerm = sanitizeTerm(kv.val)
			continue
		}
		overrideUpper[strings.ToUpper(kv.key)] = struct{}{}
	}
	out := make([]string, 0, len(base)+len(overrides)+2)
	hasColorTerm := false
	for _, kv := range base {
		k, _, ok := strings.Cut(kv, "=")
		if !ok || k == "" {
			continue
		}
		if strings.EqualFold(k, "TERM") {
			continue
		}
		if _, overridden := overrideUpper[strings.ToUpper(k)]; overridden {
			// Note (N10): inherited proxy env stays untouched unless explicitly in overrides.
			continue
		}
		if strings.EqualFold(k, "COLORTERM") {
			hasColorTerm = true
		}
		out = append(out, kv)
	}
	for _, kv := range overrides {
		if strings.EqualFold(kv.key, "TERM") {
			continue
		}
		if strings.EqualFold(kv.key, "COLORTERM") {
			hasColorTerm = true
		}
		out = append(out, kv.key+"="+kv.val)
	}
	if !hasColorTerm {
		out = append(out, "COLORTERM=truecolor")
	}
	out = append(out, "TERM="+effectiveTerm)
	return out
}

func encodeWindowsEnvBlock(env []string) []uint16 {
	var block []uint16
	for _, kv := range env {
		if kv == "" {
			continue
		}
		block = append(block, utf16.Encode([]rune(kv))...)
		block = append(block, 0)
	}
	if len(block) == 0 {
		return []uint16{0, 0}
	}
	block = append(block, 0)
	return block
}
