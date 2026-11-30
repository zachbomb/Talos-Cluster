# ClusterTool v5 migration plan

Status: **analysis + prep plan, nothing migrated yet** (2026-11-30).
Source: https://github.com/trueforge-org/clustertool/releases/tag/v5.0.0 (2026-11-26) and the v5.0.0 source tree.

ClusterTool v5 is a breaking release with **no automatic migration**; upstream "strongly recommends" a fresh bootstrap. We will NOT re-bootstrap. A single-node production cluster can move in place, because for an already bootstrapped cluster v5 only drives day-2 Talos operations (genconfig, apply, upgrade, health) and SOPS (encrypt/decrypt/checkcrypt/hook). Bootstrap steps, Flux Operator and the app templates only run on `init`/first bootstrap.

## 1. What v5 changes, mapped to this repo

| v5 change | This repo today | Impact |
|---|---|---|
| Talhelper removed; native Talos config from `talos/clustertool.yaml` + `talos/patches/{all,control-plane,worker,nodes/<name>}/*.yaml`, rendered with `talosctl gen config --with-secrets` + `talosctl machineconfig patch` | `talos/talconfig.yaml` (talhelper schema) + `patches/*.yaml` | **Rewrite** talconfig into an inventory + patch dirs (section 3). Our existing v1alpha1 strategic-merge patches can mostly be reused as files. |
| Paths are **hardcoded relative to the working directory**: `./talos`, `./kubernetes`, `./kubernetes/config/cluster-secrets.sops.yaml`, `./.sops.yaml` (`pkg/helper/vars.go`, `pkg/sops/loadsops.go`) | `clusters/main/{talos,kubernetes,clusterenv.yaml}`; `.sops.yaml` path_regex rules are `^clusters/...` | Running v5 from `clusters/main/` breaks SOPS (it reads `.sops.yaml` from CWD, and our regexes are repo-root-relative). **The repo layout has to move** (section 4). |
| One cluster per repo; `--cluster` flag and `clusters/<name>/` removed; `clusterName` set in `clustertool.yaml` | `clusters/main/` | Move `talos` → `talos/`, `kubernetes` → `kubernetes/`. |
| Settings: single Secret `kubernetes/config/cluster-secrets.sops.yaml` (`stringData`, **values must be quoted strings**), used directly by Flux `substituteFrom`; **no generated settings ConfigMap**; **no automatic IP/CIDR splitting** | `clusterenv.yaml` (143 keys, SOPS) → generated cleartext ConfigMap `cluster-config` (139 keys) + an empty `cluster-secrets` Secret (step 1 of the earlier ConfigMap → Secret credential plan) | Fold into one `cluster-secrets` Secret. This **also completes the credential-hardening plan** (no more cleartext ConfigMap). talconfig uses the clustertool-4-derived `${MASTER1IP_IP}`/`${MASTER1IP_CIDR}`: replace with an explicit `CONTROL1IP` (plain IP) and a literal `/24` in the node patch. |
| `GITHUB_REPOSITORY` → `GIT_REPOSITORY` (validated non-empty when present) | `GITHUB_REPOSITORY` | Rename. |
| Required/validated vars: `VIP`, `GATEWAY`, `PODNET`, `SVCNET` non-empty; `DOMAIN_0*`, `GIT_REPOSITORY` non-empty when present; `VIP`/`GATEWAY`/`*_IP` plain IPs; `BLOCKY_IP`/`HEADLAMP_IP`/`ENVOY_*` must be inside `METALLB_RANGE`, `VIP`/`GATEWAY` outside | All present; Blocky .195 inside .193–.254 | OK. Check that no other key named `BLOCKY_IP`/`HEADLAMP_IP` holds a CIDR. |
| Talos secrets at `talos/secrets.sops.yaml` (talosctl secrets-bundle format) | `talos/generated/talsecret.yaml` (SOPS) | **Verified same structure** (`cluster`, `secrets`, `trustdinfo`, `certs.{etcd,k8s,k8saggregator,k8sserviceaccount,os}`). `git mv` it, then update the `.sops.yaml` rule. Cluster identity is preserved. |
| `talosctl gen config` is run **without `--talos-version`**: the bundled talosctl's current defaults apply | talhelper generated with the 1.13/1.14 contract | New defaults appear, including **`workloadIsolation: true`** (confirmed with talosctl 1.14 `gen config`). Already countered by `patches/security-profile.yaml` (commit 810535754); upstream does the same in `60-security.yaml`. Diff everything else with a dry-run apply before applying. |
| Install config via `UnattendedInstallConfig` (installer image with a **schematic ID**, `provisioning.diskSelector`) | talconfig `schematic.customization` (extensions + `net.ifnames=0`) and `installDiskSelector: size <= 2400GB`; the last generated installer was `factory.talos.dev/metal-installer/a627a843...:v1.13.5` | Compute the schematic ID for our extension list (factory.talos.dev `POST /schematics`, deterministic) and pin it in `nodes/k8s-control-1/00-install.yaml`. v5 warns about schematic mismatches before apply. |
| Storage: user volumes are `volumeType: directory`; Longhorn/OpenEBS at `/var/mnt/longhorn`, `/var/mnt/openebs`; "changing paths does not move data" | Longhorn at `/var/lib/longhorn` + the SSD UserVolume at `/var/mnt/longhorn-ssd`; OpenEBS `/var/openebs/local` (unused) | **Do NOT adopt upstream `31-storage.yaml`.** Keep our kubelet extraMounts and `uservolume-longhorn-ssd.yaml` as-is. |
| Network template: `LinkAliasConfig mgmt` + `LinkConfig` + `Layer2VIPConfig link: mgmt` | `eth0` (we boot with `net.ifnames=0`), VIP on eth0, nameservers 1.1.1.1/8.8.8.8 | Write node patches against `eth0` (or alias `mgmt` with a selector matching our NIC). Keep the `net.ifnames=0` kernel arg in the schematic. |
| Ingress template: ingress-nginx replaced by Envoy Gateway (`ENVOY_INTERNAL_IP`/`ENVOY_EXTERNAL_IP`) | Traefik (.196); NGINX legacy/disabled; `NGINX_*` vars | Template only; existing clusters are not touched. Keep Traefik. `ENVOY_*` vars are optional (only validated when present). Optionally drop the stale `NGINX_*` vars. |
| Flux Operator + FluxInstance replace the Flux manifest bootstrap | Classic Flux bootstrap (`flux-system`, `flux-entry.yaml`) | Bootstrap-only; **not required** for day-2. Optional later migration. |
| `bootstrap.crd` / `bootstrap.steps` required for new bootstraps and confirmed resumes | n/a (already bootstrapped) | Add a minimal, correct list anyway (DR rebuild path): kube-prometheus-stack CRDs, cluster-secrets, deploy key, sops-age, cert-manager, clusterissuer, metallb(+config), snapshot-controller, longhorn, volsync, cloudnative-pg, flux. |
| `talos apply` = `talosctl apply-config -f talos/generated/<node>.yaml` + **any extra args passed through** | `clustertool talos apply` (talhelper output) | Use `-- --dry-run` first, then `--mode=no-reboot` / `staged` deliberately. The **apply-drift landmine still applies** (memory: the node carries old encryption-config/audit files; a full apply reboots). |
| `clustertool encrypt` no longer stages files; `githook` reinstalls the hook; `.git/hooks/pre-commit.local` runs after checks; binary-file SOPS support; respects `.sops.yaml` `stores`/`mac_only_encrypted` | v4 `encrypt` auto-stages everything; tracked hook in `.githooks/pre-commit` | Better behaviour. Check whether `core.hooksPath=.githooks` makes v5's `.git/hooks` hook moot. Keep our SOPS guard. |
| Helm 4 SDK, server-side apply, field manager aligned with Flux | n/a (only used during bootstrap) | No day-2 impact. |
| Included templates add CNPG + **Barman Cloud plugin**, Valkey Operator | We run CNPG 0.29.2; Barman plugin not installed | Lines up with the TrueCharts common2026 DB migration (immich/paperless backups need the plugin). Track there. |
| `genks` limited to `kubernetes/apps/` | n/a | After the layout move, `genks` would only scan `kubernetes/apps/`. Our layers (`kube-system`, `system`, `core`, `networking`) sit beside `apps/`: keep generating their kustomizations by hand, or nest them under `apps/` (not recommended: very large diff). |

## 2. Prerequisites (do before touching v5)

1. **Backups verified restorable**: VolSync restic snapshots for app PVCs, CNPG backups (immich), and an etcd snapshot (`talosctl etcd snapshot`). Keep a copy of the age key.
2. **Reconcile the apply drift** recorded in memory (`reference_talos_tooling_and_apply_drift_2026_07_23`): `talosctl apply-config --dry-run` of today's config against the node. Decide on the stale encryption-config/audit files first. v5 makes the same full-config apply.
3. Keep ClusterTool **4.0.0** as the rollback tool until v5 has done one successful dry-run apply plus one real `--mode=no-reboot` apply.
4. Download the v5.0.0 binary yourself (`clustertool_5.0.0_darwin_all`) next to the v4 one, as `./clustertool5`, until cut-over. Its bundled talosctl must match the Talos minor (v5 warns otherwise).

## 3. Talos config translation (talconfig.yaml → native)

`talos/clustertool.yaml`:
```yaml
apiVersion: clustertool/v1
kind: ClusterConfig
clusterName: main
# renovate: datasource=github-releases depName=siderolabs/talos
talosVersion: v1.14.7
# renovate: datasource=docker depName=ghcr.io/siderolabs/kubelet
kubernetesVersion: v1.36.4
nodes:
  - name: k8s-control-1       # keep the real hostname
    role: control-plane
    address: ${CONTROL1IP}
bootstrap: {crd: [...], steps: [...]}   # section 1, DR path only
```

| talconfig today | Native v5 location |
|---|---|
| `patches: @./patches/all.yaml` (proxy disabled, time, kubelet extraArgs/extraConfig/extraMounts, hostDNS, sysctls, registry mirrors) | `talos/patches/all/10-all.yaml`, reused as-is (v1alpha1 strategic merge is still accepted). Later split into `TimeSyncConfig`/`KubeletConfig`/`SysctlConfig`/`RegistryMirrorConfig` docs as Talos deprecates the v1alpha1 fields. |
| `patches/security-profile.yaml` | `talos/patches/all/60-security.yaml` |
| `controlPlane.patches`: `controlplane.yaml` (etcd, scheduler config), `nvidia.yaml`, `uservolume-longhorn-ssd.yaml` | `talos/patches/control-plane/`. The SSD UserVolume could go under `nodes/k8s-control-1/` instead, since it is node-specific. |
| `controlPlane.kernelModules` (nvme_tcp, vfio_pci, uio_pci_generic, i915, nvidia) | `KernelModuleConfig` docs (one per module). Since Talos 1.14.5, modules requested by drivers load on demand, but keep the explicit list. |
| `controlPlane.schematic` (extensions + `net.ifnames=0`) | Schematic ID in `nodes/k8s-control-1/00-install.yaml` → `UnattendedInstallConfig.installer.image`. |
| `controlPlane.machineFiles` → `/etc/cri/conf.d/20-customization.part` | `CRICustomizationConfig` doc (`talos/patches/all/42-cri.yaml`). `machine.files` is deprecated in Talos 1.14. |
| `controlPlane.machineFiles` → `/var/etc/nfsmount.conf` | `EtcFileConfig name: nfsmount.conf` (`43-nfs.yaml`), same content (nfsvers=4.2, hard, nconnect=16, noatime). |
| `nodes[0]`: hostname, `ipAddress`, `installDiskSelector size <= 2400GB`, `networkInterfaces eth0` (address, default route, VIP), nameservers | `nodes/k8s-control-1/`: `HostnameConfig`, `UnattendedInstallConfig.provisioning.diskSelector` (CEL: `disk.size <= 2400u * GB`), `LinkConfig eth0` + `addresses ${CONTROL1IP}/24` + route via `${GATEWAY}`, `Layer2VIPConfig name: ${VIP} link: eth0`, `ResolverConfig` (1.1.1.1, 8.8.8.8, plus our hostDNS settings). |
| `worker:` section | No workers exist, so drop it. Patches stay available under `talos/patches/worker/` for later. |
| `talosVersion`/`kubernetesVersion` Renovate comments | Move to `clustertool.yaml` (upstream already annotates them). Keep `flux-system/flux/upgradesettings.yaml` (system-upgrade-controller) in sync. Pushing a bump there **upgrades and reboots the node**. |

**Validation gate:** `./clustertool5 genconfig`, then `talosctl validate --mode metal` on `talos/generated/k8s-control-1.yaml`, then diff against `talosctl get machineconfig -o yaml` from the live node, then `./clustertool5 talos apply -- --dry-run`. Investigate every diff line before any real apply.

## 4. Repository layout move

Target: `talos/`, `kubernetes/{config,repositories,flux-entry,apps}` at the repo root (our layer dirs `flux-system`, `kube-system`, `system`, `core`, `networking`, `apps` stay as children of `kubernetes/`).

Touch list:
- `git mv talos talos`, `git mv kubernetes kubernetes`, and move `generated/talsecret.yaml` → `talos/secrets.sops.yaml`.
- Every `ks.yaml` `spec.path: kubernetes/...` → `kubernetes/...` (mechanical; verify with the ref-check script used on 2026-11-30).
- `flux-entry.yaml` and the in-cluster root Kustomization `flux-system` path (from `gotk-sync`) → new path.
- `.sops.yaml` `path_regex` rules (`^clusters...`, `talsecret.yaml`, `^talos/patches/...`).
- CI: `talos-config-validate.yaml` (paths + it uses talhelper; replace with `talosctl validate` on v5 output), `talos-k8s-compat.yaml`, `prometheus-rules-ci.yaml`, `.github/scripts/*`, Renovate `ignorePaths`/managers, gitleaks config.
- `scripts/` (gitignored helpers), CLAUDE.md, `.claude/rules/*.md` path globs, docs links.
- Settings: create `kubernetes/config/cluster-secrets.sops.yaml` (merge of `clusterenv.yaml` + the `cluster-config` ConfigMap, values quoted), point every `substituteFrom` at the Secret only, and delete the ConfigMap after one clean reconcile.

**Flux sequencing (avoid prune storms):**
1. `flux suspend kustomization --all` (and suspend helm-controller reconciles if paranoid; see the IM death-spiral memory).
2. Push the move commit.
3. Patch the root `flux-system` Kustomization (or the GitRepository/`flux-entry`) path to the new location. Confirm `flux build`/`kustomize build` on the new tree is clean.
4. Resume the layers one at a time in dependency order (flux-system → kube-system → system → core → networking → apps), watching for "pruned" events. Kustomization object names do not change, so no objects should be garbage-collected. A prune line means stop.
5. Rollback: revert the commit and restore the old path.

## 5. Order of work

1. Prerequisites (section 2).
2. Settings Secret consolidation. Can run first, on clustertool 4, because Flux only cares about the Secret's name. It also closes the cleartext-credentials gap.
3. Talos translation in a branch; validation gate (section 3) with `clustertool5`.
4. Layout move (section 4) in a maintenance window.
5. Cut over: `clustertool5` becomes `clustertool`; update CLAUDE.md commands and memory; retire `forgetool` and talhelper references.
6. Optional later: Flux Operator, Barman Cloud plugin (needed anyway for TrueCharts common2026 CNPG backups), Envoy Gateway (no: we keep Traefik).

## 6. Open questions

- Does v5's bootstrap-state detection recognise our existing cluster cleanly, so `talos apply` never offers to bootstrap? Answer **no** if it asks. Check `pkg/gencmd/bootstrap_state.go` behaviour on first use.
- Schematic ID for the current extension list (it may differ from `a627a843...` if extensions changed since 1.13.5).
- Whether to keep `eth0` naming (`net.ifnames=0`) or move to v5's `mgmt` link alias.

## 7. Status 2026-11-30 (branch `clustertool-v5`)

Built and verified, not yet cut over:
- **Layout:** `clusters/main/kubernetes` → `kubernetes/`, `repositories` → `kubernetes/repositories`, `clusters/main/talos` → `talos/`. Every path is rewritten. Verified identical: both roots and all 108 child Kustomizations build exactly the same 434 objects as before (line-by-line diff).
- **Settings:** `kubernetes/config/cluster-secrets.sops.yaml` (147 vars, incl. new `CONTROL1IP`, `GIT_REPOSITORY`), still applied by the `flux` Kustomization (`../../config`), so it is never pruned. `clusterenv.yaml` removed. The `cluster-config` ConfigMap stays until stage 2b-2.
- **Talos:** `talos/clustertool.yaml` + 17 native 1.14 documents that reproduce the LIVE node, not talconfig.yaml (they had drifted). **`clustertool genconfig` (v5.0.0) completes successfully.** `talosctl apply-config --dry-run` against the node reports "Applied configuration without a reboot".
  - Kept on purpose: legacy `machine.kubelet` (the 1.14 `KubeletConfig` doc has no `extraMounts`; Longhorn's default disk is `/var/lib/longhorn`); PodSecurity defaults pinned to `privileged` (the 1.14 default `baseline` would reject pods); control-plane taint deleted; flannel deleted; kube-proxy off.
  - Changes the first apply WILL make: drops the dead `encryption-config` / `audit-policy` files and their API server mounts; containerd v3 keys; `nfsmount.conf` via `EtcFileConfig`; Talos 1.14 defaults (e.g. `FilesystemTrimConfig`).
  - Never applied, decide separately: talconfig's 10Gb TCP sysctls, inotify limits, `vm.nr_hugepages=1024` (2 GiB), kernel modules nvme_tcp/vfio_pci/uio_pci_generic/i915, PodSecurity exemptions list, scheduler PodTopologySpread profile.
- **CI/tooling:** `talos-config-validate.yaml` replays genconfig with talosctl (no talhelper, no age key; verified locally), the compat check reads `talos/clustertool.yaml`, the pre-commit SOPS guard covers `*.sops.yaml`, and the `.claude/rules` globs and CLAUDE.md are updated.

## 8. Cutover runbook

The roots are `flux-entry` (path `./clusters/main/kubernetes`, self-managed) and `flux-entry-repos` (path `./repositories`, applied at bootstrap, not self-managed). The `cluster` GitRepository already includes `/kubernetes` (pre-step pushed 68e7c4700).

1. Check: `flux get kustomizations` all Ready; recent VolSync and CNPG backups exist.
2. Suspend the two roots: `flux suspend kustomization flux-entry flux-entry-repos`. Children keep running on their last applied revision.
3. Merge `clustertool-v5` into `main` and push.
4. Repoint the roots in the cluster:
   `kubectl -n flux-system patch kustomization flux-entry --type merge -p '{"spec":{"path":"./kubernetes"}}'`
   `kubectl -n flux-system patch kustomization flux-entry-repos --type merge -p '{"spec":{"path":"./kubernetes/repositories"}}'`
5. Resume `flux-entry-repos` first: it re-applies the GitRepository (include list becomes `/kubernetes` only) and the Helm repos. Then resume `flux-entry`: it re-applies all 108 child Kustomizations with their new `spec.path`.
6. Watch: no "pruned"/"deleted" lines in kustomize-controller events, all Kustomizations Ready on the new revision. Kustomization names are unchanged, so children keep their inventories.
7. Rollback: `git revert` the merge, patch both paths back, resume.
