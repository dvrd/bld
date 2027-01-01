package bld

// Starting and waiting for processes.
//
// On Darwin, `core:os` identifies a child by its start time, which the kernel
// refuses to report for a setuid program such as `sudo` or `ps`. `os.process_start`
// then returns an empty Process, so its exit status can never be read.
// Here the child is started with `posix_spawnp` and reaped by pid instead.

import "core:os"
import "core:strings"
import "core:sys/posix"

when ODIN_OS == .Darwin {
    foreign import _libsystem "system:System"

    @(private = "file", default_calling_convention = "c")
    foreign _libsystem {
        posix_spawn_file_actions_init    :: proc(actions: ^rawptr) -> posix.Errno ---
        posix_spawn_file_actions_destroy :: proc(actions: ^rawptr) -> posix.Errno ---
        posix_spawn_file_actions_adddup2 :: proc(actions: ^rawptr, fd, new_fd: i32) -> posix.Errno ---
        posix_spawn_file_actions_addopen :: proc(actions: ^rawptr, fd: i32, path: cstring, flags: posix.O_Flags, mode: posix.mode_t) -> posix.Errno ---
    }

    // Start a process. As in `core:os`, a nil stream is connected to /dev/null.
    _process_start :: proc(desc: os.Process_Desc) -> (process: os.Process, err: os.Error) {
        if len(desc.command) == 0 do return {}, .Invalid_Command

        actions: rawptr
        if errno := posix_spawn_file_actions_init(&actions); errno != .NONE do return {}, errno
        defer posix_spawn_file_actions_destroy(&actions)

        for file, fd in ([3]^os.File{desc.stdin, desc.stdout, desc.stderr}) {
            errno: posix.Errno
            if file == nil {
                errno = posix_spawn_file_actions_addopen(&actions, i32(fd), "/dev/null", {.RDWR}, {})
            } else {
                errno = posix_spawn_file_actions_adddup2(&actions, i32(os.fd(file)), i32(fd))
            }
            if errno != .NONE do return {}, errno
        }

        argv := make([]cstring, len(desc.command) + 1, context.temp_allocator)
        for arg, i in desc.command {
            argv[i] = strings.clone_to_cstring(arg, context.temp_allocator)
        }

        pid: posix.pid_t
        if errno := posix.posix_spawnp(&pid, argv[0], &actions, nil, raw_data(argv), posix.environ); errno != .NONE {
            return {}, errno
        }
        return os.Process{pid = int(pid)}, nil
    }

    // Wait for a process started by `_process_start` and reap it.
    _process_wait :: proc(process: os.Process) -> (state: os.Process_State, err: os.Error) {
        state.pid = process.pid
        // waitpid(0) and waitpid(-1) would reap an unrelated child.
        if process.pid <= 0 do return state, posix.Errno.ECHILD

        status: i32
        for posix.waitpid(posix.pid_t(process.pid), &status, {}) < 0 {
            if errno := posix.errno(); errno != .EINTR do return state, errno
        }
        state.exited = true
        if posix.WIFEXITED(status) {
            state.exit_code = int(posix.WEXITSTATUS(status))
            state.success = state.exit_code == 0
        } else {
            state.exit_code = int(posix.WTERMSIG(status))
        }
        return state, nil
    }
} else {
    _process_start :: proc(desc: os.Process_Desc) -> (os.Process, os.Error) {
        return os.process_start(desc)
    }

    _process_wait :: proc(process: os.Process) -> (os.Process_State, os.Error) {
        return os.process_wait(process)
    }
}

// Run a process to completion and return its stdout. Its stderr is discarded.
_process_capture :: proc(command: []string, allocator := context.allocator) -> (state: os.Process_State, stdout: []u8, err: os.Error) {
    reader, writer := os.pipe() or_return
    defer os.close(reader)

    process, start_err := _process_start({command = command, stdout = writer})
    // Close our write end so the read below ends when the child exits.
    os.close(writer)
    if start_err != nil do return {}, nil, start_err

    output := make([dynamic]u8, allocator)
    buf: [4096]u8
    for {
        n, read_err := os.read(reader, buf[:])
        if n > 0 do append(&output, ..buf[:n])
        if read_err != nil || n <= 0 do break
    }
    state, err = _process_wait(process)
    return state, output[:], err
}
