import glob, ipaddress, os, socket, ssl
HOST = os.environ.get("TARGET_HOST", "login.microsoftonline.com")
proxy = os.environ.get("HTTPS_PROXY") or os.environ.get("https_proxy") or ""
noproxy = os.environ.get("NO_PROXY") or os.environ.get("no_proxy") or ""
print("target        :", HOST)
try:
    ips = sorted({a[4][0] for a in socket.getaddrinfo(HOST, 443, proto=socket.IPPROTO_TCP)})
    print("resolves to   :", ", ".join(f"{ip} ({'private' if ipaddress.ip_address(ip).is_private else 'public'})" for ip in ips))
except OSError as e:
    ips = []; print("resolves to   : DNS ERROR", e)
print("HTTPS_PROXY   :", proxy or "(none)")
print("NO_PROXY      :", noproxy or "(none)")

def bypass():   # same rules as Go's net/http (httpproxy): *, .domain / domain suffix, IP, CIDR
    for e in (x.strip().lower() for x in noproxy.split(",") if x.strip()):
        if e == "*": return True
        if "/" in e:
            try:
                if any(ipaddress.ip_address(ip) in ipaddress.ip_network(e, strict=False) for ip in [HOST] + []): return True
            except ValueError: pass
            continue
        h = HOST.lower(); d = e.lstrip("*").lstrip(".")
        if h == d or h.endswith("." + d): return True
    return False
if proxy and bypass():
    print("              -> NO_PROXY matches: direct connection (like Go)"); proxy = ""

def connect():
    if proxy:
        p = proxy.split("://", 1)[-1].rstrip("/"); ph, pp = (p.rsplit(":", 1) + ["3128"])[:2]
        s = socket.create_connection((ph.split("@")[-1], int(pp)), 10)
        s.sendall(f"CONNECT {HOST}:443 HTTP/1.1\r\nHost: {HOST}:443\r\n\r\n".encode())
        print("proxy CONNECT :", s.recv(4096).decode(errors="replace").split("\r\n")[0])
        return s
    return socket.create_connection((HOST, 443), 10)

def decode(pem):
    fd = os.memfd_create("cert"); os.write(fd, pem.encode())     # in memory (read-only rootfs)
    c = ssl._ssl._test_decode_cert(f"/proc/self/fd/{fd}"); os.close(fd); return c
fmt = lambda n: ", ".join("=".join(x) for r in n for x in r)

ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
try:
    tls = ctx.wrap_socket(connect(), server_hostname=HOST)
except (OSError, ssl.SSLError) as e:
    print(f"\nRESULT: CONNECTION FAILED ({'via proxy' if proxy else 'direct'}) -> {type(e).__name__}: {e}")
    raise SystemExit(1)
pems = [ssl.DER_cert_to_PEM_cert(d if isinstance(d, bytes) else d.public_bytes()) for d in tls.get_unverified_chain()]
tls.close()
print(f"\nchain presented by the server/proxy ({len(pems)} certs):")
for i, pem in enumerate(pems):
    c = decode(pem)
    print(f"  [{i}] subject : {fmt(c['subject'])}\n      issuer  : {fmt(c['issuer'])}\n      serial  : {c.get('serialNumber')}\n      validity: {c.get('notBefore')} -> {c.get('notAfter')}")

# trust store like the Mimir/Loki/Tempo images: default bundle + custom CAs (/certs, optional ConfigMap)
default = open("/etc/ssl/certs/ca-certificates.crt").read() if os.path.exists("/etc/ssl/certs/ca-certificates.crt") else ""
custom = [p for p in sorted(glob.glob("/certs/*")) if os.path.isfile(p)]
print("\ncustom CAs    :", ", ".join(os.path.basename(p) for p in custom) or "(none mounted)")
for p in custom:
    for blk in open(p).read().split("-----END CERTIFICATE-----"):
        if "BEGIN CERTIFICATE" in blk:
            c = decode(blk[blk.index("-----BEGIN"):] + "-----END CERTIFICATE-----\n")
            print(f"  {os.path.basename(p)}: {fmt(c['subject'])} | serial {c.get('serialNumber')}")
v = ssl.create_default_context(cadata=default + "\n" + "\n".join(open(p).read() for p in custom))
try:
    v.wrap_socket(connect(), server_hostname=HOST).close()
    print("\nRESULT: TRUSTED with default bundle + custom CAs")
except ssl.SSLCertVerificationError as e:
    print("\nRESULT: NOT trusted with default bundle + custom CAs ->", e.verify_message)

print("\n----- PEM chain (public certificates, paste this for analysis) -----")
print("".join(pems), end="")
