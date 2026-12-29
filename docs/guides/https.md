# 🔒 HTTPS and trust

The stack is served over HTTPS by default:
- **Platform and storefront** use the ASP.NET Core development certificate. `build.ps1` exports it (`dotnet dev-certs`) and `start.ps1` delivers it to the containers through a Docker volume. Only the module source paths need Docker Desktop File Sharing.
- **Elasticsearch and Kibana** use their own certificates from a local setup CA. The Docker platform trusts that CA through `SSL_CERT_DIR` (the CA in the certificates volume joins the system roots); a platform run from source trusts it through the CA fingerprint in its settings file.
- Use `-allowInsecureHttp` to get plain HTTP instead. The stack is never served over both at once.

> [!WARNING]
> - **In HTTPS mode (the default)** Elasticsearch and Kibana run with security on, and the passwords come from `.env`.
> - **In HTTP mode** (`-allowInsecureHttp`, and every folder migrated from 1.x) they run with security off (`xpack.security.enabled=false`): anyone who can reach the published ports can read or change the indexes.
> - **Ports bind to `127.0.0.1`** (`BIND_ADDRESS`), so only your machine reaches the stack. `BIND_ADDRESS=0.0.0.0` in `.env` opens it to other machines: use it only on a network you trust, and never in HTTP mode. Mailpit has no authentication, so its ports stay on `127.0.0.1` whatever `BIND_ADDRESS` is.
>
> For production, see the documentation of [Elasticsearch](https://www.elastic.co/guide/en/elasticsearch/reference/current/secure-cluster.html) and [Kibana](https://www.elastic.co/guide/en/kibana/current/using-kibana-with-security.html).

## Trusting the development certificate

Until the development certificate is trusted, browsers and tools warn about it. The interactive installer offers to trust it for you; nothing else in start-local changes what your machine trusts. If you declined, or installed without questions, choose one route:

1. `dotnet dev-certs https --trust`, then restart the browser.
   - **Windows and macOS:** the system asks you to confirm.
   - **Ubuntu and Fedora:** install `certutil` first (`sudo apt install libnss3-tools`, or `sudo dnf install nss-tools`). The command then reports an error and says that some clients trust the certificate: the browsers do. For `curl` and .NET, also set `SSL_CERT_DIR` to the trust folder followed by your distribution's OpenSSL certificate folder, for example on Ubuntu `export SSL_CERT_DIR="$HOME/.aspnet/dev-certs/trust:/usr/lib/ssl/certs"`; `dotnet dev-certs https --trust --verbose` prints the exact value.
2. Copy the exported certificate into the Linux system store, for `curl` and other tools that read it:
   ```bash
   sudo cp backend/certs/localhost.pem /usr/local/share/ca-certificates/start-local-dev.crt
   sudo update-ca-certificates
   ```

**Extra CAs for the Docker platform (`EXTRA_CA_CERTS`).** List certificate files, `;`-separated, and `start.ps1` mounts each read-only into the platform container and adds their folder to `SSL_CERT_DIR` next to the system roots. Use it for a development certificate issued by a local CA, or for one platform that calls another by its `.dev.internal` URL. It works in every role. A file is trusted by itself only when it is self-signed or a CA: a leaf certificate issued by a local CA needs that CA's file. `start.ps1` refuses an entry that is not a file. On Docker Desktop the files must be inside its shared folders (Settings, Resources, File sharing), or Docker refuses the mount.

The Elasticsearch setup CA is trusted the same way after you copy it out of the setup container: `docker compose cp es-setup:/usr/share/elasticsearch/config/certs/ca/ca.crt ./ca.crt`.

**Renewing the development certificate.** The .NET development certificate expires after a year. To renew it:
1. `dotnet dev-certs https --clean`, then `dotnet dev-certs https --trust` (this creates a new certificate and trusts it as in route 1).
2. Delete `backend/certs` in the solution folder. `start.ps1` exports the certificate again when `backend/certs/localhost.pem` is missing (`build.ps1` in HTTPS mode exports it on every run).
3. `./stop.ps1`, then `./start.ps1`. Every HTTPS start copies `backend/certs` into the certificates volume; the platform and storefront containers read the certificate when they start, so they must be recreated, which `stop.ps1` does by removing them.

If you trust the certificate through route 2, copy the new `backend/certs/localhost.pem` into the system store again after step 3.
