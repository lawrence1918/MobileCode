"""
Mac-side stand-in for StikDebug's UTM JIT script, for development on a USB/Wi-Fi paired device.

UTM's QEMU (iOS 26+) maps its TCG buffer RX and, when a debugger is attached, executes
`brk #0x69` with x0 = region address, x1 = region size. The debugger then writes one byte
(0x69) at the start of every 16 KB page of that region, which lets the app write code there
afterwards, skips the brk and detaches.

    xcrun lldb --batch -o "device list" -o "device select <udid>" -o "device process attach -p <pid>" \
        -o "command script import scripts/lldb_jit.py" -o "mc_jit"

`scripts/run-device-jit.sh` launches the app stopped and runs this for you.
"""
import time

import lldb

BRK_0x69 = 0xD4200D20
PAGE = 16 * 1024
MAX_REGION = 4 << 30


def _log(msg):
    print(f"[mc_jit] {msg}", flush=True)


_prepared = set()


def _handle_brk(process, thread):
    """None: not our brk. True: region prepared and PC advanced. False: PC could not be advanced."""
    frame = thread.GetFrameAtIndex(0)
    pc = frame.GetPC()
    err = lldb.SBError()
    insn = process.ReadUnsignedFromMemory(pc, 4, err)
    if not err.Success() or insn != BRK_0x69:
        return None
    addr = frame.FindRegister("x0").GetValueAsUnsigned()
    size = frame.FindRegister("x1").GetValueAsUnsigned()
    if (addr, size) in _prepared:
        pass
    elif size == 0 or size > MAX_REGION:
        _log(f"ignoring brk #0x69 with size {size}")
    else:
        pages = (size + PAGE - 1) // PAGE
        refused = 0
        t0 = time.time()
        for i in range(pages):
            werr = lldb.SBError()
            process.WriteMemory(addr + i * PAGE, b"\x69", werr)
            if not werr.Success():
                refused += 1
        _log(f"prepared {size >> 20} MB at {addr:#x} ({pages} pages, {refused} refused) in {time.time() - t0:.1f}s")
        _prepared.add((addr, size))
    # Step over the brk. The CoreDevice attach refuses lldb's own register writes, so send the
    # gdb-remote P packet (pc is register 0x20 in debugserver's arm64 numbering) straight to
    # debugserver, with the thread suffix, and verify with a p packet.
    tid = thread.GetThreadID()
    val = (pc + 4).to_bytes(8, "little").hex()
    ci = process.GetTarget().GetDebugger().GetCommandInterpreter()
    out = []
    for pkt in (f"P20={val};thread:{tid:x};", f"p20;thread:{tid:x};"):
        ret = lldb.SBCommandReturnObject()
        ci.HandleCommand(f"process plugin packet send '{pkt}'", ret)
        out.append((ret.GetOutput() + ret.GetError()).strip().replace("\n", " | "))
    _log(f"pc write {pc:#x}+4: {out}")
    reply = out[-1].rsplit("response:", 1)[-1].strip()
    try:
        new_pc = int.from_bytes(bytes.fromhex(reply[:16]), "little")
    except ValueError:
        new_pc = pc
    # Drop lldb's cached registers so the resume uses the new pc.
    ci.HandleCommand("process plugin packet send 'QThreadSuffixSupported'", lldb.SBCommandReturnObject())
    ci.HandleCommand("flush", lldb.SBCommandReturnObject())
    return new_pc == pc + 4


def _resume_then_detach(debugger, process):
    """Detaching while the brk exception is still pending re-delivers it as SIGTRAP and kills the
    app. Resume past the brk first (with the new PC), then interrupt and detach from a clean stop."""
    debugger.SetAsync(True)
    process.Continue()
    time.sleep(0.3)
    process.Stop()
    for _ in range(100):
        if process.GetState() == lldb.eStateStopped:
            break
        time.sleep(0.05)
    process.Detach()
    debugger.SetAsync(False)


def mc_jit(debugger, command, result, internal_dict):
    """Run after `device select <udid>` + `device process attach -p <pid>`."""
    debugger.SetAsync(False)
    ci = debugger.GetCommandInterpreter()
    ret = lldb.SBCommandReturnObject()
    process = debugger.GetSelectedTarget().GetProcess()
    if not process.IsValid():
        result.SetError("no attached process")
        return
    _log(f"attached to pid {process.GetProcessID()}")
    # QEMU uses SIGUSR1/SIGUSR2 to kick vCPU threads; never stop on those.
    ci.HandleCommand("process handle -s false -n false -p true SIGUSR1 SIGUSR2 SIGPIPE SIGALRM SIGCHLD", ret)

    deadline = time.time() + 900
    while time.time() < deadline:
        process.Continue()
        state = process.GetState()
        if state in (lldb.eStateExited, lldb.eStateDetached, lldb.eStateCrashed):
            _log(f"process ended (state {lldb.SBDebugger.StateAsCString(state)})")
            return
        handled = None
        for thread in process:
            if thread.GetStopReason() in (lldb.eStopReasonException, lldb.eStopReasonBreakpoint, lldb.eStopReasonSignal):
                r = _handle_brk(process, thread)
                if r is not None:
                    handled = r
        if handled is False:
            _log("could not step over brk #0x69; killing the app instead of leaving it hung")
            process.Kill()
            return
        if handled:
            _resume_then_detach(debugger, process)
            _log("JIT region prepared, detached; QEMU continues on its own")
            return
        stops = [f"{t.GetThreadID()}:{t.GetStopDescription(200)}" for t in process
                 if t.GetStopReason() not in (lldb.eStopReasonNone, lldb.eStopReasonInvalid)]
        _log(f"unrelated stop, continuing: {stops}")
    _log("timed out waiting for brk #0x69; detaching")
    process.Detach()


def mc_detach(debugger, command, result, internal_dict):
    """Classic JIT enable: once attached, wait for the stop and detach right away.
    The process keeps CS_DEBUGGED but is no longer traced."""
    process = debugger.GetSelectedTarget().GetProcess()
    for _ in range(100):
        if process.IsValid() and process.GetState() == lldb.eStateStopped:
            break
        time.sleep(0.1)
    if not process.IsValid():
        result.SetError("no attached process")
        return
    err = process.Detach()
    _log(f"detached from pid {process.GetProcessID()}: {err.Success() and 'ok' or err.GetCString()}")


def mc_bt(debugger, command, result, internal_dict):
    """Diagnostics: wait for the attach stop, print every thread's top frames, detach."""
    process = debugger.GetSelectedTarget().GetProcess()
    for _ in range(300):
        if process.IsValid() and process.GetState() == lldb.eStateStopped:
            break
        time.sleep(0.1)
    if not process.IsValid() or process.GetState() != lldb.eStateStopped:
        result.SetError("process not stopped")
        return
    depth = int(command) if command.strip() else 12
    for thread in process:
        print(f"thread {thread.GetIndexID()} {thread.GetName() or ''} {thread.GetQueueName() or ''}")
        for i in range(min(depth, thread.GetNumFrames())):
            f = thread.GetFrameAtIndex(i)
            mod = f.GetModule().GetFileSpec().GetFilename() or "?"
            print(f"    {mod} {f.GetFunctionName() or hex(f.GetPC())}")
    process.Detach()
    _log("detached")


def __lldb_init_module(debugger, internal_dict):
    debugger.HandleCommand("command script add -f lldb_jit.mc_bt mc_bt")
    debugger.HandleCommand("command script add -f lldb_jit.mc_jit mc_jit")
    debugger.HandleCommand("command script add -f lldb_jit.mc_detach mc_detach")
