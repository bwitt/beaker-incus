# beaker-incus

[![License](https://img.shields.io/github/license/bwitt/beaker-incus.svg)](https://github.com/bwitt/beaker-incus/blob/main/LICENSE)
[![Test](https://github.com/bwitt/beaker-incus/actions/workflows/test.yml/badge.svg)](https://github.com/bwitt/beaker-incus/actions/workflows/test.yml)

Beaker library to use [Incus](https://linuxcontainers.org/incus/) virtual machines as test hosts.

## Requirements

* Incus with virtual machine support (`/dev/kvm`, QEMU, OVMF and `genisoimage` for the agent disk)
* The user running beaker can use the Incus socket (e.g. is in the `incus-admin` group)

## Usage

Set `hypervisor: incus` and an Incus image for each host. Images come from
any remote Incus knows about; the `/cloud` variants from `images:` include
cloud-init, which beaker-incus uses to set up each VM.

```yaml
HOSTS:
  debian13-64-1:
    platform: debian-13-amd64
    hypervisor: incus
    incus_image: images:debian/13/cloud
    roles:
      - agent
CONFIG:
  log_level: verbose
```

beaker-hostgenerator writes these settings for you with `--hypervisor incus`.

### Host settings

| Setting | Default | Description |
|---|---|---|
| `incus_image` | (required) | Image to launch, e.g. `images:debian/13/cloud` |
| `incus_cpus` | `2` | `limits.cpu` |
| `incus_memory` | `2GiB` | `limits.memory` |
| `incus_disk` | `20GiB` | Root disk size |
| `incus_config` | `{}` (see below for EL8 and Arch Linux) | Extra instance config, merged over the defaults |

On EL8 the default instance config sets `raw.qemu` to
`-fw_cfg name=opt/org.tianocore/UninstallMemAttrProtocol,string=y`. Without it
the shim in EL8 images crashes in the UEFI firmware before the kernel starts.
On Arch Linux it sets `security.secureboot` to `false`, as the image boots unsigned.

### Options

| Option | Default | Description |
|---|---|---|
| `incus_timeout` | `300` | Seconds to wait for a VM to boot and get an address |

### Guest changes

Through cloud-init, beaker-incus makes the VM look like a Vagrant box:

* sets the hostname to the full host name and writes `/etc/hosts` so hosts
  resolve each other
* installs `openssh-server` and `wget`, which the images lack, and lets root log
  in with a key generated for the run
* on Arch Linux, lists several mirrors, as the image has only one
* skips the default user, whose groups (e.g. `netdev`) would be created as
  normal groups, and leaves `sshd_config` to the package
* on EL and Fedora, installs the SELinux policy, which the images lack, reboots
  once to relabel in permissive mode, then sets SELinux to enforcing, and lets
  the Incus agent run under it

### State

beaker-incus keeps the SSH key and the names of the instances it created in
`.beaker-incus/` in the working directory, so hosts can be reused with
`BEAKER_PROVISION=no` and destroyed later.

## Development

```sh
bundle install
bundle exec rake test:spec
# Needs Incus with VM support
bundle exec rake test:acceptance
```

## License

This gem is licensed under the Apache-2 license.
