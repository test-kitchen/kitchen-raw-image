# kitchen-raw-image

Use Test Kitchen to customise a local ARM64 Linux disk image and package a
compressed copy. V1 accepts a 512-byte-sector MBR or GPT image with one ext4
partition containing the root filesystem and `/boot`.

On macOS, select the local ARM64 Docker Desktop context. The helper uses
temporary Linux mounts and loop devices inside Docker. Use a trusted source
image and cookbooks. Build the helper and obtain its local image ID.

```sh
docker build --platform linux/arm64 -t kitchen-raw-image:local helper
docker image inspect kitchen-raw-image:local --format '{{.Id}}'
```

Include the plugin in the project's Gemfile. Set the input checksum over the
file as supplied, including compression for `.img.xz`. Use an explicit
partition number, such as `1`, and put the compressed export outside the
private workspace.

```yaml
driver:
  name: raw_image
  source: base.img.xz
  source_sha256: <64-character SHA-256>
  root_partition: 1
  helper_image: sha256:<local helper image ID>
  export: candidate.img.xz
  seal_command: /bin/bash /run/kitchen/work/data/seal.sh
transport:
  name: raw_image
provisioner:
  name: raw_image
  script: bootstrap.sh
  data_path: data
platforms:
  - name: noble-arm64
suites:
  - name: image
```

The provisioner extends Kitchen's Shell provisioner. It uploads its script and
data to the temporary build workspace at `/run/kitchen/work`. Invoke
`/opt/cinc/bin/cinc-client -z` there. Configure Cinc's cookbook, cache, backup,
checksum and lockfile paths under that workspace. The helper includes Cinc
19.4.46 and presents it through a read-only mount. Guest commands and uploads
use the `raw_image` transport.

```sh
bundle exec kitchen create
bundle exec kitchen converge
bundle exec kitchen package
bundle exec kitchen destroy
```

Package requires successful convergence, runs the optional sealing command,
then unmounts before compressing. Successful package atomically replaces the
configured export. A failure leaves the previous export and the private work
image available. Destroy removes the private image and its staging files.

### HAProxy cookbook smoke test

Copy `test/haproxy` to a temporary directory. Under its `data/cookbooks`,
stage the Sous Chefs `haproxy` cookbook at
`3d7138905e6217f68988bcee9453e8f2c37dfe63` and `yum-epel` at
`0ae39de8b609c2904012f4da4cf261b6e3361f74`. Export `SOURCE_IMAGE` (an
absolute path to an ARM64 Ubuntu Noble image with ext4 partition 1),
`SOURCE_SHA256` and `HELPER_IMAGE` (local Docker image ID). Run the Kitchen
lifecycle above from that directory. The recipe installs the distribution
package, configures a loopback listener, and enables the service offline.
Mount the exported image read-only to verify the listener in
`/etc/haproxy/haproxy.cfg`, `haproxy -c -f /etc/haproxy/haproxy.cfg`, and
`systemctl --root=/ is-enabled haproxy.service` inside its root filesystem.
