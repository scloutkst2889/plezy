#include "my_application.h"

#if defined(__linux__)
#include <sys/prctl.h>
#endif

#ifdef PLEZY_USE_JEMALLOC
// Prevent Linux khugepaged (transparent_hugepage=always, max_ptes_none=511) from
// collapsing sparse 4 KiB slabs into 2 MiB AnonHugePages (thp:never), force
// direct MADV_DONTNEED reclamation instead of MADV_FREE LazyFree retention
// (muzzy_decay_ms:0, dirty_decay_ms:250), route 1080p/1440p vs.RGBH frames
// (12.53-22.12 MiB) through normal decaying arenas (oversize_threshold:33554432),
// and unmap empty extents (retain:false). Can be overridden via MALLOC_CONF.
extern "C" {
extern const char* malloc_conf;
const char* malloc_conf =
    "narenas:4,background_thread:true,dirty_decay_ms:250,muzzy_decay_ms:0,"
    "thp:never,oversize_threshold:33554432,retain:false";
}
#endif

namespace {
#if defined(__linux__) && defined(PR_SET_THP_DISABLE)
__attribute__((constructor)) void DisableProcessTransparentHugePages() {
  (void)prctl(PR_SET_THP_DISABLE, 1, 0, 0, 0);
}
#endif
}  // namespace

int main(int argc, char** argv) {
#if defined(__linux__) && defined(PR_SET_THP_DISABLE)
  (void)prctl(PR_SET_THP_DISABLE, 1, 0, 0, 0);
#endif
  g_autoptr(MyApplication) app = my_application_new();
  return g_application_run(G_APPLICATION(app), argc, argv);
}
