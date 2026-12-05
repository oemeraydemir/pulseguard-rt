# Step 7 — Build and deploy

This step cross-compiles the three processes with the QNX `qcc` toolchain and
deploys them to the guest.

---

## 7.1 The build script

[`scripts/build.sh`](../scripts/build.sh) builds all three binaries into
`codelab/bin/`:

```bash
./codelab/scripts/build.sh
```

The script:

1. Locates the QNX SDP (uses `QNX_BASE` if set, else probes common
   locations).
2. Sources `qnxsdp-env.sh` to set `QNX_HOST` / `QNX_TARGET` and put `qcc` on
   `PATH`.
3. Builds each source with:

   ```bash
   qcc -O2 -Wall -o bin/<name> code/<name>.c
   ```

Expected output (excerpt):

```
== building sensor_sim -> .../codelab/bin/sensor_sim ==
== building rt_controller -> .../codelab/bin/rt_controller ==
== building safe_state_manager -> .../codelab/bin/safe_state_manager ==
OK: built 3 ELF binaries for QNX x86_64:
  .../codelab/bin/sensor_sim      (14056 bytes)
  ...
```

The resulting files are `ELF 64-bit LSB pie executable, x86-64 ... interpreter
/usr/lib/ldqnx-64.so.2`.

**Output directory.** The default `codelab/bin` is shipped present, so the
default invocation runs deterministically. To write the binaries elsewhere,
use the `OUT_DIR` override:

```bash
OUT_DIR=/some/existing/dir ./codelab/scripts/build.sh
```

> **Troubleshooting**
> - If `qcc` is not found, set `QNX_BASE` to your SDP root, or make sure
>   `$QNX_HOST/usr/bin` is on your `PATH`.
> - On some restricted filesystems, a brand-new output directory may not be
>   visible to the native linker on the first attempt. `build.sh` re-checks
>   the directory and retries once; if it still fails, point `OUT_DIR` at an
>   already-existing directory. It never reports success unless all three
>   binaries exist and are non-empty.

---

## 7.2 Deploying to the guest

[`scripts/run_demo.sh`](../scripts/run_demo.sh) builds, deploys, and runs the
demo. It transfers the binaries to the guest directory `/data/home/root/codelab/`
using `ssh` + `cat` (more reliable than `scp`/sftp on this QNX target).

The guest address is taken from `GUEST` if set, otherwise it is auto-discovered
by probing the host-only subnet:

```bash
GUEST=root@192.168.56.103 ./codelab/scripts/run_demo.sh
```

If you prefer to deploy manually:

```bash
GUEST=root@192.168.56.103
ssh "$GUEST" "mkdir -p /data/home/root/codelab"
for f in sensor_sim rt_controller safe_state_manager; do
  cat codelab/bin/$f | ssh "$GUEST" "cat > /data/home/root/codelab/$f"
done
ssh "$GUEST" "chmod +x /data/home/root/codelab/sensor_sim \
  /data/home/root/codelab/rt_controller /data/home/root/codelab/safe_state_manager"
```

> **Note (QNX-specific):** Overwriting an in-use executable with `scp` can
> fail with `dest open ... Failure` / `Resource busy`; the `ssh cat` method
> above (used by the demo script) avoids this.

---

## 7.3 Verify on the guest

```bash
ssh root@192.168.56.103 "ls -l /data/home/root/codelab/"
```

You should see the three executables.

Next: [Step 8 — run the demo](08-run-demo.md).
