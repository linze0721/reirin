import { lookup } from "node:dns/promises";
import { isIP } from "node:net";
import { docker, requireDocker, withContainer, withInternalNetwork } from "./deepswe";
import { asRecord } from "./metrics";

export interface Endpoint {
  host: string;
  port: number;
}

export function endpoint(value: unknown, setting: string): Endpoint {
  let url: URL;
  try {
    if (typeof value !== "string") throw new Error();
    url = new URL(value);
  } catch {
    throw new Error(`${setting} must be a URL for an egress relay`);
  }
  if (!(url.protocol === "https:" || url.protocol === "http:") || url.username || url.password ||
      !/^[a-z0-9][a-z0-9.-]*$/i.test(url.hostname) || isIP(url.hostname)) {
    throw new Error(`${setting} needs an HTTP(S) URL with a DNS hostname and no embedded credentials`);
  }
  const port = Number(url.port || (url.protocol === "https:" ? 443 : 80));
  if (port < 1) throw new Error(`${setting} must use a nonzero port`);
  return { host: url.hostname, port };
}

// The relay takes a fixed destination hostname and port list, not a client-
// supplied target. Streaming bytes unchanged leaves TLS trust with reirin.
const TCP_RELAY = String.raw`
import asyncio
import sys

host = sys.argv[1]
ports = [int(port) for port in sys.argv[2:]]

async def copy(source, dest):
    while chunk := await source.read(65536):
        dest.write(chunk)
        await dest.drain()
    dest.write_eof()

async def relay(client_in, client_out):
    upstream_out = None
    pipes = []
    try:
        port = client_out.get_extra_info("sockname")[1]
        upstream_in, upstream_out = await asyncio.wait_for(asyncio.open_connection(host, port), timeout=15)
        pipes = [asyncio.create_task(copy(client_in, upstream_out)), asyncio.create_task(copy(upstream_in, client_out))]
        await asyncio.gather(*pipes)
    except (OSError, asyncio.TimeoutError):
        pass
    finally:
        for pipe in pipes:
            pipe.cancel()
        if upstream_out is not None:
            upstream_out.close()
        client_out.close()

async def main():
    servers = [await asyncio.start_server(relay, "0.0.0.0", port) for port in ports]
    await asyncio.gather(*(server.serve_forever() for server in servers))

asyncio.run(main())
`;

export async function withRestrictedEgress<T>(image: string, endpoints: readonly Endpoint[], run: (networkArgs: string[]) => Promise<T>): Promise<T> {
  const hosts = new Map<string, Set<number>>();
  for (const { host, port } of endpoints) {
    const ports = hosts.get(host) ?? new Set<number>();
    ports.add(port);
    hosts.set(host, ports);
  }
  return withInternalNetwork(async network => {
    const entries = [...hosts.entries()];
    const args = ["--network", network, "--dns", "127.0.0.1", "--cap-drop", "NET_RAW"];
    async function attach(index: number): Promise<T> {
      const entry = entries[index];
      if (!entry) return run(args);
      const [host, ports] = entry;
      // The relay is the only dual-homed process. It cannot route packets or
      // change that policy; only its fixed TCP listeners accept connections.
      return withContainer(async name => {
        requireDocker(await docker([
          "run", "--detach", "--name", name, "--pull", "never", "--network", "bridge",
          "--cap-drop", "ALL", "--security-opt", "no-new-privileges", "--read-only",
          "--sysctl", "net.ipv4.ip_forward=0", "--sysctl", "net.ipv4.ip_unprivileged_port_start=0",
          "--entrypoint", "python3", image, "-I", "-c", TCP_RELAY, host, ...[...ports].map(String),
        ]), "Start fixed-destination TCP relay");
        requireDocker(await docker(["network", "connect", network, name]), "Attach relay to isolated agent bridge");
        const result = requireDocker(await docker([
          "container", "inspect", "--format", "{{json .NetworkSettings.Networks}}", name,
        ]), "Find relay address");
        const ip = asRecord(asRecord(JSON.parse(result.stdout.toString()))?.[network])?.IPAddress;
        if (typeof ip !== "string" || isIP(ip) !== 4) throw new Error("Relay has no IPv4 address on the isolated bridge");
        args.push("--add-host", `${host}:${ip}`);
        return attach(index + 1);
      });
    }
    return attach(0);
  });
}

const PROBE = String.raw`
import json
import socket
import sys

host, address, port = sys.argv[1], sys.argv[2], int(sys.argv[3])
try:
    socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
    dns_blocked = False
except socket.gaierror:
    dns_blocked = True
try:
    with socket.create_connection((address, port), timeout=3):
        direct_tcp_blocked = False
except OSError:
    direct_tcp_blocked = True
print(json.dumps({"host": host, "address": address, "port": port, "dns_blocked": dns_blocked,
                  "direct_tcp_blocked": direct_tcp_blocked}))
sys.exit(0 if dns_blocked and direct_tcp_blocked else 1)
`;

export async function proveUpstreamBlocked(container: string, repositoryUrl: string | undefined, allowed: readonly Endpoint[]) {
  const upstream = endpoint(repositoryUrl, "Task metadata repository_url");
  if (allowed.some(({ host }) => host === upstream.host)) throw new Error("The upstream repository cannot also be an allowed egress host");
  // Resolve on the host so a working DNS block in the container cannot mask an
  // accidental direct route to the upstream IP.
  const { address } = await lookup(upstream.host, { family: 4 });
  return requireDocker(await docker([
    "exec", container, "python3", "-I", "-c", PROBE, upstream.host, address, String(upstream.port),
  ], { timeoutMs: 15_000 }), "Verify upstream DNS and direct TCP are blocked").stdout;
}
