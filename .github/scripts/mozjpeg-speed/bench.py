import os
import random
import statistics
import sys


def cpu_seconds(program, image):
    devnull = os.open(os.devnull, os.O_WRONLY)
    pid = os.posix_spawn(program, [program, "-outfile", os.devnull, image], os.environ,
                         file_actions=[(os.POSIX_SPAWN_DUP2, devnull, 1)])
    os.close(devnull)
    _, status, usage = os.wait4(pid, 0)
    if status != 0:
        sys.exit(f"{program} {image}: status {status}")
    return usage.ru_utime + usage.ru_stime


def main():
    rounds = int(sys.argv[1])
    out = sys.argv[2]
    variants = [v.split(":")[0] for v in sys.argv[3].split(",")]
    parents = [variants.index(v.split(":")[1]) if ":" in v else 0 for v in sys.argv[3].split(",")]
    programs = sys.argv[4].split(",")
    images = sys.argv[5:]
    os.sched_setaffinity(0, {max(os.sched_getaffinity(0))})
    for program in programs:
        cpu_seconds(program, images[0])
    totals = [[0.0] * len(variants) for _ in range(rounds)]
    order = random.Random(1)
    for r in range(rounds):
        shuffled = images[:]
        order.shuffle(shuffled)
        for i, image in enumerate(shuffled):
            start = (r + i) % len(variants)
            for k in range(len(variants)):
                v = (start + k) % len(variants)
                totals[r][v] += cpu_seconds(programs[v], image)
    with open(out, "w") as f:
        f.write("| variant | CPU seconds per pass, median | against base, median | min | max | against its parent | parent |\n")
        f.write("|---|---|---|---|---|---|---|\n")
        medians = [statistics.median(totals[r][v] for r in range(rounds)) for v in range(len(variants))]
        for v, name in enumerate(variants):
            ratios = [totals[r][v] / totals[r][0] for r in range(rounds)]
            step = [totals[r][v] / totals[r][parents[v]] for r in range(rounds)]
            f.write(f"| {name} | {medians[v]:.3f} | {100 * (statistics.median(ratios) - 1):+.2f}% | {100 * (min(ratios) - 1):+.2f}% | "
                    f"{100 * (max(ratios) - 1):+.2f}% | {100 * (statistics.median(step) - 1):+.2f}% | {variants[parents[v]]} |\n")
        f.write(f"\n{rounds} passes over {len(images)} images; each pass runs every variant on each image in a rotated order; "
                f"CPU time is user plus system time of cjpeg, on one CPU.\n")


main()
