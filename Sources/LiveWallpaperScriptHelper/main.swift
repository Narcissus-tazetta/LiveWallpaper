import SceneScriptEngine
import XPC

// The XPC service that runs scene scripts. It is sandboxed and may compile JIT code; the
// app, which has Full Disk Access, never runs other people's scripts with JIT itself.
xpc_main { peer in
    SceneScriptService.serve(peer)
}
