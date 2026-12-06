"""Build diagnostic sources to time admission and execution of workspace searches.

Run against a disposable source copy. The production executable has no probes.
When running that build, set WG_SEARCH_TIMINGS to a writable path (preferably
tmpfs). Each binary record contains five monotonic timestamps in nanoseconds.
"""

from pathlib import Path
import argparse
import math
import statistics
import struct


def instrument(root):
    path = root / "lib/service.ml"
    source = path.read_text()
    substitutions = [
        ("open Core\n", """open Core

external search_tick : unit -> int = "wg_search_tick" [@@noalloc]
external search_sample : int -> int -> int -> int -> int -> unit = "wg_search_sample" [@@noalloc]
"""),
        ("      let submit_search request workspace =",
         "      let submit_search request workspace =\n        let arrived = search_tick () in"),
        ("            Search_admission.with_slot search_slots ~workspace ~f:(fun () ->",
         "            Search_admission.with_slot search_slots ~workspace ~f:(fun () ->\n              let acquired = search_tick () in"),
        ("Eio.Executor_pool.submit_exn search_pool ~weight:1.", """let submit_work work =
                   let response, start, finish =
                     Eio.Executor_pool.submit_exn search_pool ~weight:1. (fun () ->
                       let start = search_tick () in
                       let response = work () in
                       response, start, search_tick ())
                   in
                   search_sample arrived acquired start finish (search_tick ());
                   response
                 in
                 submit_work"""),
    ]
    # Ignore indentation introduced by the formatter within the expression.
    import re
    for old, new in substitutions:
        pattern = r"\s+".join(re.escape(word) for word in old.strip().split())
        source, count = re.subn(pattern, lambda _: new.strip(), source, count=1)
        if count != 1:
            raise ValueError(f"probe anchor missing: {old}")
    path.write_text(source)
    with (root / "lib/platform_stubs.c").open("a") as stubs:
        stubs.write("""
#include <stdint.h>
#include <time.h>
static int wg_search_fd = -1;
__attribute__((constructor)) static void wg_open_search_timings(void) {
    const char *path = getenv("WG_SEARCH_TIMINGS");
    if (path) wg_search_fd = open(path, O_WRONLY|O_CREAT|O_APPEND|O_CLOEXEC, 0600);
}
CAMLprim value wg_search_tick(value unit) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return Val_long((int64_t)t.tv_sec * 1000000000 + t.tv_nsec);
}
CAMLprim value wg_search_sample(value a, value b, value c, value d, value e) {
    int64_t row[] = {Long_val(a), Long_val(b), Long_val(c), Long_val(d), Long_val(e)};
    if (wg_search_fd >= 0 && write(wg_search_fd, row, sizeof(row)) != sizeof(row))
        _exit(124);
    return Val_unit;
}
""")


def summarize(path):
    rows = list(struct.iter_unpack("=5q", path.read_bytes()))
    print("samples", len(rows))
    for name, start, end in [("queue", 0, 1), ("occupancy", 1, 4), ("execution", 2, 3)]:
        values = sorted((r[end] - r[start]) / 1000 for r in rows)
        print(name, "mean/p50/p95/p99 µs", *[round(v, 2) for v in (
            statistics.mean(values), *(values[math.ceil(p * len(values)) - 1] for p in (.5, .95, .99)))])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    tasks = parser.add_mutually_exclusive_group(required=True)
    tasks.add_argument("--instrument", type=Path)
    tasks.add_argument("--summarize", type=Path)
    args = parser.parse_args()
    if args.instrument:
        instrument(args.instrument)
    else:
        summarize(args.summarize)
