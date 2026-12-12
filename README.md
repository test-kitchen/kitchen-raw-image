# kitchen-raw-image

Use Test Kitchen to customise a local raw Linux disk image and package a
copy for flashing or deployment. The driver preserves the original image and
works on a private copy. It supports 512-byte-sector MBR and GPT layouts with
an ext2, ext3 or ext4 root filesystem. Select additional ext or FAT partitions
explicitly when the guest uses a separate boot or data filesystem. For a raw
filesystem with no partition table, use `root_partition: disk`.

Use a local Linux Docker engine or Docker Desktop. The Docker engine needs
Linux loop mounts and support for running the guest's architecture. Use a
trusted source image and provisioning inputs. Build the helper for the guest's
architecture and obtain its local image ID.

```sh
platform=linux/amd64
docker build --platform "$platform" -t kitchen-raw-image:local helper
docker image inspect kitchen-raw-image:local --format '{{.Id}}'
```

Use `linux/arm64` for ARM64 or `linux/amd64` for x86-64. Match the platform
you built in `driver.helper_platform`, which defaults to `linux/arm64`.
Include the plugin in the project's Gemfile and set the input checksum over
the file as supplied, including compression for `.xz` inputs. Set the root
partition number and put the export outside the private workspace.

```yaml
driver:
  name: raw_image
  source: base.img.xz
  source_sha256: <64-character SHA-256>
  root_partition: 1
  helper_image: sha256:<local helper image ID>
  helper_platform: linux/amd64
  export: candidate.img.xz
  seal_recipe: seal.rb
transport:
  name: raw_image
provisioner:
  name: raw_image
  data_path: data
platforms:
  - name: linux-disk
suites:
  - name: image
    run_list: ['recipe[my_image]']
```

Place cookbook sources under `data/cookbooks`. The provisioner stages its own
Cinc local-mode configuration and cache, and supplies the suite run list
and attributes. The helper mounts the pinned Cinc runtime temporarily.
Guest commands and uploads use the `raw_image` transport.

## Other CPU architectures and QEMU

The default helper includes Cinc for `linux/amd64` and `linux/arm64`.
For a guest architecture with an available Linux base image, build the
`shell-helper` target and use `provisioner.command`. For example, a 32-bit
ARMv7 guest uses:

```sh
docker build --platform linux/arm/v7 --target shell-helper \
  -t kitchen-raw-image:armv7 helper
```

Set `driver.helper_platform` to `linux/arm/v7` and `driver.helper_image` to
that helper's image ID. Shell-only helpers run commands and uploads. Use a
Cinc helper for cookbooks or `seal_recipe`.

For cross-architecture builds, configure QEMU user-mode emulation on the
Docker engine. The engine needs a `binfmt_misc` registration with the `F`
flag so guest executables can run inside the chroot. Kitchen still needs
Linux loop mounts and a helper matching the guest architecture. See
[Docker's multi-platform guide][docker-multi-platform]
for setup. Use a separate full-system emulator or a target device for
kernel and boot verification.

[docker-multi-platform]: https://docs.docker.com/build/building/multi-platform/

## Image layouts and provisioning

For a Raspberry Pi Ubuntu image with firmware on partition 1 and root on
partition 2, use these settings in the `driver` configuration. Check the
partition numbers and guest mount paths for your exact image first.

```yaml
root_partition: 2
mounts:
  /boot/firmware: 1
```

For Armbian, use the partition containing the ext root and configure any
separate boot mount at its guest path. Use the supplied `.img.xz` directly,
or decompress other archive formats first. Kitchen creates missing mount
directories on the private copy. It leaves partitions you omit
unmounted. Filesystems outside the list above, encrypted roots, and disk
images without a runnable Linux guest require a different workflow.

To provision without a cookbook or a guest Cinc runtime, set an optional
`command`. It runs in the guest via `/bin/sh` and must succeed before Kitchen
will package the image. Use `uploads` to stage a local file or script if
needed. This example sets a hostname on the root partition.

```yaml
provisioner:
  name: raw_image
  command: 'printf "%s\n" example > /etc/hostname'
```

## Build and export

```sh
bundle exec kitchen create
bundle exec kitchen converge
bundle exec kitchen package
bundle exec kitchen destroy
```

Package requires successful convergence, runs the optional Ruby `seal_recipe`,
then unmounts before writing the export. Packaging atomically replaces the
configured export. A failure leaves the previous export and the private work
image available. Destroy removes the private image and its staging files.
Use `.img` or `.raw` for a directly flashable image, `.img.xz` or `.raw.xz`
for XZ compression, or `.tar` for an archive with one `disk.img` member.
Kitchen does not boot the export. Verify firmware and boot behaviour on the
target board or in a compatible emulator.

Kitchen checks the destination before sealing. Before replacing a tar archive,
it checks the member list and compares the extracted bytes with the sealed disk.
This adds a read of both files without storing another copy. Kitchen ignores
`TAR_OPTIONS` when creating and checking the archive.

If sealing or the subsequent inspection fails or is interrupted, run
`kitchen converge` successfully before packaging again. The private disk can
contain partial changes. If convergence cannot undo them, destroy the instance
and create it again from the verified source. If only the export failed, you
can retry `kitchen package`. A retry runs the configured seal recipe again.

## HAProxy cookbook smoke test

Copy `test/haproxy` to a temporary directory. Under its `data/cookbooks`,
stage the Sous Chefs `haproxy` cookbook at
`3d7138905e6217f68988bcee9453e8f2c37dfe63` and `yum-epel` at
`0ae39de8b609c2904012f4da4cf261b6e3361f74`. Export `SOURCE_IMAGE` (an
absolute path to an ARM64 Ubuntu Noble image with ext4 partition 1),
`SOURCE_SHA256` and `HELPER_IMAGE` (local Docker image ID). Run the Kitchen
lifecycle above from that directory. The recipe installs the distribution
package, configures a loopback listener, and enables the service offline.
Extract `disk.img` from the tar and mount it read-only to verify the listener in
`/etc/haproxy/haproxy.cfg`, `haproxy -c -f /etc/haproxy/haproxy.cfg`, and
`systemctl --root=/ is-enabled haproxy.service` inside its root filesystem.
