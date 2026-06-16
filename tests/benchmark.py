#!/usr/bin/env python3
"""
FortiAIGate Benchmark Tool
===========================
Sends concurrent POST requests to the FortiAIGate AI Gateway endpoint
and measures throughput, latency, and error rates.

Runs locally on your Mac — no server component needed.

Usage:
    python3 benchmark.py --url http://<ALB>/v1/chat/completions \
                         --concurrency 100 \
                         --total 1000 \
                         --api-key sk-xxx

    # Quick smoke test
    python3 benchmark.py --url http://<ALB>/v1/chat/completions -c 5 -n 20

    # Save results to file
    python3 benchmark.py --url http://<ALB>/v1/chat/completions -c 100 -n 1000 \
                         --output results/gpu-test.json

Requirements:
    pip3 install aiohttp   (only external dependency)
"""

import argparse
import asyncio
import json
import statistics
import sys
import time
from dataclasses import dataclass, field

try:
    import aiohttp
except ImportError:
    print("ERROR: aiohttp not installed. Run: pip3 install aiohttp")
    sys.exit(1)


# ---------------------------------------------------------------------------
# Test prompts — varied to simulate real usage
# ---------------------------------------------------------------------------
PROMPTS = [
    "Explain quantum computing in simple terms.",
    "Write a short poem about the ocean.",
    "What are the benefits of exercise?",
    "Summarize the plot of Romeo and Juliet.",
    "How does machine learning work?",
    "Describe the water cycle.",
    "What is the capital of France?",
    "Explain how HTTPS works.",
    "Write a haiku about programming.",
    "What causes seasons on Earth?",
    "How do vaccines work?",
    "Explain the theory of relativity simply.",
    "What is blockchain?",
    "Describe how a CPU works.",
    "What is photosynthesis?",
]


@dataclass
class RequestResult:
    success: bool
    status_code: int = 0
    latency_ms: float = 0.0
    error: str = ""
    prompt: str = ""


@dataclass
class BenchmarkStats:
    total: int = 0
    successes: int = 0
    failures: int = 0
    latencies: list = field(default_factory=list)
    errors: dict = field(default_factory=dict)
    start_time: float = 0.0
    end_time: float = 0.0

    @property
    def duration_s(self):
        return self.end_time - self.start_time

    @property
    def requests_per_sec(self):
        return self.total / self.duration_s if self.duration_s > 0 else 0

    @property
    def error_rate(self):
        return self.failures / self.total * 100 if self.total > 0 else 0

    def percentile(self, p):
        if not self.latencies:
            return 0.0
        sorted_lat = sorted(self.latencies)
        idx = int(len(sorted_lat) * p / 100)
        return sorted_lat[min(idx, len(sorted_lat) - 1)]


async def send_request(
    session: aiohttp.ClientSession,
    url: str,
    headers: dict,
    prompt: str,
    timeout_s: int,
) -> RequestResult:
    """Send a single POST request and measure latency."""
    payload = {
        "model": "qwen3.7-plus",
        "messages": [{"role": "user", "content": prompt}],
        "max_tokens": 100,
    }

    start = time.monotonic()
    try:
        async with session.post(
            url, json=payload, headers=headers,
            timeout=aiohttp.ClientTimeout(total=timeout_s)
        ) as resp:
            latency = (time.monotonic() - start) * 1000
            body = await resp.text()

            if resp.status == 200:
                return RequestResult(
                    success=True, status_code=resp.status,
                    latency_ms=latency, prompt=prompt,
                )
            else:
                return RequestResult(
                    success=False, status_code=resp.status,
                    latency_ms=latency, error=body[:200], prompt=prompt,
                )
    except asyncio.TimeoutError:
        latency = (time.monotonic() - start) * 1000
        return RequestResult(
            success=False, latency_ms=latency,
            error=f"Timeout after {timeout_s}s", prompt=prompt,
        )
    except Exception as e:
        latency = (time.monotonic() - start) * 1000
        return RequestResult(
            success=False, latency_ms=latency,
            error=str(e)[:200], prompt=prompt,
        )


async def run_benchmark(args):
    """Run the benchmark with the given parameters."""
    stats = BenchmarkStats(total=args.total)
    semaphore = asyncio.Semaphore(args.concurrency)

    headers = {"Content-Type": "application/json"}
    if args.api_key:
        headers["Authorization"] = f"Bearer {args.api_key}"

    connector = aiohttp.TCPConnector(limit=args.concurrency, force_close=False)

    print(f"\n{'='*60}")
    print(f" FortiAIGate Benchmark")
    print(f"{'='*60}")
    print(f" URL:         {args.url}")
    print(f" Concurrency: {args.concurrency}")
    print(f" Total:       {args.total}")
    print(f" API Key:     {'set' if args.api_key else 'not set'}")
    print(f" Timeout:     {args.timeout}s per request")
    print(f"{'='*60}\n")

    async with aiohttp.ClientSession(connector=connector) as session:

        async def bounded_request(idx):
            async with semaphore:
                prompt = PROMPTS[idx % len(PROMPTS)]
                result = await send_request(
                    session, args.url, headers, prompt, args.timeout
                )
                # Update stats
                if result.success:
                    stats.successes += 1
                    stats.latencies.append(result.latency_ms)
                else:
                    stats.failures += 1
                    err_key = f"{result.status_code}: {result.error[:80]}"
                    stats.errors[err_key] = stats.errors.get(err_key, 0) + 1

                # Progress reporting
                done = stats.successes + stats.failures
                if done % max(1, args.total // 20) == 0 or done == args.total:
                    pct = done / args.total * 100
                    print(f"  Progress: {done}/{args.total} ({pct:.0f}%) — "
                          f"ok: {stats.successes}, fail: {stats.failures}")

                return result

        stats.start_time = time.monotonic()
        tasks = [bounded_request(i) for i in range(args.total)]
        results = await asyncio.gather(*tasks)
        stats.end_time = time.monotonic()

    # -----------------------------------------------------------------------
    # Print results
    # -----------------------------------------------------------------------
    print(f"\n{'='*60}")
    print(f" Results")
    print(f"{'='*60}")
    print(f" Duration:     {stats.duration_s:.1f}s")
    print(f" Throughput:   {stats.requests_per_sec:.1f} req/s")
    print(f" Success:      {stats.successes}/{stats.total} "
          f"({100 - stats.error_rate:.1f}%)")
    print(f" Errors:       {stats.failures}/{stats.total} "
          f"({stats.error_rate:.1f}%)")

    if stats.latencies:
        print(f"\n Latency (ms):")
        print(f"   min:    {min(stats.latencies):>10.0f}")
        print(f"   p50:    {stats.percentile(50):>10.0f}")
        print(f"   p90:    {stats.percentile(90):>10.0f}")
        print(f"   p95:    {stats.percentile(95):>10.0f}")
        print(f"   p99:    {stats.percentile(99):>10.0f}")
        print(f"   max:    {max(stats.latencies):>10.0f}")
        print(f"   mean:   {statistics.mean(stats.latencies):>10.0f}")
        print(f"   stddev: {statistics.stdev(stats.latencies) if len(stats.latencies) > 1 else 0:>10.0f}")

    if stats.errors:
        print(f"\n Error breakdown:")
        for err, count in sorted(stats.errors.items(), key=lambda x: -x[1]):
            print(f"   [{count:>4}x] {err}")

    print(f"{'='*60}\n")

    # -----------------------------------------------------------------------
    # Save results to file if requested
    # -----------------------------------------------------------------------
    if args.output:
        output = {
            "config": {
                "url": args.url,
                "concurrency": args.concurrency,
                "total": args.total,
                "timeout": args.timeout,
                "api_key_set": bool(args.api_key),
            },
            "results": {
                "duration_s": round(stats.duration_s, 2),
                "requests_per_sec": round(stats.requests_per_sec, 2),
                "successes": stats.successes,
                "failures": stats.failures,
                "error_rate_pct": round(stats.error_rate, 2),
                "latency_ms": {
                    "min": round(min(stats.latencies), 0) if stats.latencies else 0,
                    "p50": round(stats.percentile(50), 0),
                    "p90": round(stats.percentile(90), 0),
                    "p95": round(stats.percentile(95), 0),
                    "p99": round(stats.percentile(99), 0),
                    "max": round(max(stats.latencies), 0) if stats.latencies else 0,
                    "mean": round(statistics.mean(stats.latencies), 0) if stats.latencies else 0,
                },
                "errors": stats.errors,
            },
            "timestamp": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        }
        with open(args.output, "w") as f:
            json.dump(output, f, indent=2)
        print(f" Results saved to: {args.output}\n")

    return stats


def main():
    parser = argparse.ArgumentParser(
        description="Benchmark FortiAIGate AI Gateway with concurrent requests"
    )
    parser.add_argument(
        "--url", required=True,
        help="Endpoint URL (e.g. http://<ALB>/v1/chat/completions)"
    )
    parser.add_argument(
        "-c", "--concurrency", type=int, default=10,
        help="Number of concurrent requests (default: 10)"
    )
    parser.add_argument(
        "-n", "--total", type=int, default=100,
        help="Total number of requests (default: 100)"
    )
    parser.add_argument(
        "--api-key", default="",
        help="API key for Authorization header"
    )
    parser.add_argument(
        "--timeout", type=int, default=30,
        help="Per-request timeout in seconds (default: 30)"
    )
    parser.add_argument(
        "-o", "--output", default="",
        help="Save results to JSON file"
    )

    args = parser.parse_args()

    if args.concurrency < 1 or args.total < 1:
        print("ERROR: concurrency and total must be >= 1")
        sys.exit(1)

    asyncio.run(run_benchmark(args))


if __name__ == "__main__":
    main()
