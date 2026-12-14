package lab;

import io.micrometer.core.instrument.FunctionCounter;
import io.micrometer.core.instrument.Gauge;
import io.micrometer.core.instrument.Timer;
import io.micrometer.prometheus.PrometheusMeterRegistry;
import io.vertx.core.AbstractVerticle;
import io.vertx.core.Promise;
import io.vertx.core.http.HttpConnection;
import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;

/** Burns WORK_US microseconds of CPU on the event loop per /work request, so pod capacity is known. */
final class Callee extends AbstractVerticle {
  private static volatile long sink;
  // Shared by all event loops of this pod; registered once.
  private static final AtomicInteger OPEN_CONNECTIONS = new AtomicInteger();
  private static final Path CPU_STAT = Path.of("/sys/fs/cgroup/cpu.stat"); // cgroup v2

  private final PrometheusMeterRegistry registry;
  private final int port;
  private final long workNanos = Long.parseLong(Main.env("WORK_US", "1000")) * 1_000;
  // > 0: answer with "Connection: close" once a connection is older than this, so clients
  // reconnect and kube-proxy picks a pod again (server-side max connection age).
  private final long maxConnAgeNanos = Long.parseLong(Main.env("MAX_CONN_AGE_MS", "0")) * 1_000_000;
  private final Map<HttpConnection, Long> openedAt = new HashMap<>();
  // Per event loop, so no locking: a connection always stays on the loop that accepted it.
  private final Map<HttpConnection, AtomicLong> requestsPerConnection = new HashMap<>();

  Callee(PrometheusMeterRegistry registry, int port) {
    this.registry = registry;
    this.port = port;
  }

  @Override
  public void start(Promise<Void> started) {
    // Handler time only: queueing before the handler runs is invisible here (see eBPF section).
    Timer timer = Timer.builder("callee_request").publishPercentileHistogram().register(registry);
    registry.gauge("callee_open_connections", OPEN_CONNECTIONS);
    FunctionCounter.builder("callee_cpu_throttled_periods", CPU_STAT, p -> cpuStat(p, "nr_throttled")).register(registry);
    FunctionCounter.builder("callee_cpu_periods", CPU_STAT, p -> cpuStat(p, "nr_periods")).register(registry);
    FunctionCounter.builder("callee_cpu_throttled_seconds", CPU_STAT, p -> cpuStat(p, "throttled_usec") / 1e6).register(registry);

    vertx.createHttpServer()
        .connectionHandler(conn -> {
          OPEN_CONNECTIONS.incrementAndGet();
          AtomicLong count = new AtomicLong();
          requestsPerConnection.put(conn, count);
          openedAt.put(conn, System.nanoTime());
          // remote = caller pod IP:ephemeral port, i.e. one series per TCP connection.
          Gauge gauge = Gauge.builder("callee_connection_requests", count, AtomicLong::get)
              .tag("remote", String.valueOf(conn.remoteAddress()))
              .register(registry);
          conn.closeHandler(v -> {
            OPEN_CONNECTIONS.decrementAndGet();
            requestsPerConnection.remove(conn);
            openedAt.remove(conn);
            registry.remove(gauge);
          });
        })
        .requestHandler(req -> {
          switch (req.path()) {
            case "/work" -> {
              long t0 = System.nanoTime();
              AtomicLong count = requestsPerConnection.get(req.connection());
              if (count != null) {
                count.incrementAndGet();
              }
              burn(workNanos);
              Long opened = openedAt.get(req.connection());
              if (maxConnAgeNanos > 0 && opened != null && System.nanoTime() - opened > maxConnAgeNanos) {
                req.response().putHeader("Connection", "close");
              }
              req.response().end("ok");
              timer.record(System.nanoTime() - t0, TimeUnit.NANOSECONDS);
            }
            case "/metrics" -> req.response()
                .putHeader("content-type", "text/plain; version=0.0.4")
                .end(registry.scrape());
            case "/health" -> req.response().end("ok");
            default -> req.response().setStatusCode(404).end();
          }
        })
        .listen(port)
        .<Void>mapEmpty()
        .onComplete(started);
  }

  /** Reads one field of cgroup v2 cpu.stat; NaN when not available (e.g. cgroup v1). */
  static double cpuStat(Path file, String field) {
    try {
      for (String line : Files.readAllLines(file)) {
        if (line.startsWith(field + " ")) {
          return Double.parseDouble(line.substring(field.length() + 1).trim());
        }
      }
    } catch (IOException | NumberFormatException e) {
      // fall through
    }
    return Double.NaN;
  }

  static void burn(long nanos) {
    long end = System.nanoTime() + nanos;
    long n = 0;
    while (System.nanoTime() < end) {
      n++;
    }
    sink = n;
  }
}
