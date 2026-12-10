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
