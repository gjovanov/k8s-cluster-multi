# Storage classes

The cluster has no dynamic provisioner. Every volume is a PersistentVolume written by hand in the
deploy repository of the app that uses it, pinned to one worker, with `Retain` as its reclaim
policy. This role adds the classes such a volume names (`make storage`, phase 20).

| Class | Tier | Where the data is |
|---|---|---|
| `local-high-performance` | `tier=high-performance` (k8s-worker-2 on zeus, k8s-worker-3 on jupiter) | a directory on the worker VM, whose disk is a file on the host's NVMe RAID 1 |

No class is the default. A claim that names no class (`storageClassName: ""`) gets none, as before:
the hostPath volumes of the older apps are untouched by this role.

## What a class here does and does not do

- It is a name. `provisioner: kubernetes.io/no-provisioner` makes no volume, so a claim of the
  class stays `Pending` until a PersistentVolume of the same class exists.
- `volumeBindingMode: WaitForFirstConsumer` binds a claim only when a pod asks for it. A claim
  that is reserved for its volume (see below) binds at once.
- It does not replicate and it does not move. A pod with a local volume runs on the volume's node
  and nowhere else. When that worker is down, so is the pod.
- It enforces no size. `capacity` on the volume is a label: the directory shares the worker's
  root disk. Check `df -h /` on the worker before a volume that will grow.

## A volume of an app

The directory is made on the worker first. A `local` volume, unlike a `hostPath` one, is never
created by the kubelet, and a pod whose directory is missing stays in `ContainerCreating`.

```bash
make ssh-worker-2      # or ssh-worker-3
sudo mkdir -p /data/<app> && sudo chown <uid>:<gid> /data/<app>
```

Then the volume and its claim, in the app's deploy repository. They are applied once by hand and
kept out of the app's kustomization, so a prune can never delete them.

```yaml
apiVersion: v1
kind: PersistentVolume
metadata:
  name: <app>-data
spec:
  capacity:
    storage: 10Gi
  accessModes: [ReadWriteOnce]
  persistentVolumeReclaimPolicy: Retain
  storageClassName: local-high-performance
  # Reserved for one claim: several apps share the class, and without this any claim of the
  # class that fits could take the volume.
  claimRef:
    namespace: <app>
    name: <app>-data
  local:
    path: /data/<app>
  nodeAffinity:
    required:
      nodeSelectorTerms:
        - matchExpressions:
            - key: kubernetes.io/hostname
              operator: In
              values: [k8s-worker-2]
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: <app>-data
  namespace: <app>
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: local-high-performance
  volumeName: <app>-data
  resources:
    requests:
      storage: 10Gi
```

The pod needs no node selector for the volume's sake: the volume's `nodeAffinity` places it.

## Adding a class

Add an entry to `storage_classes` in `defaults/main.yml` and run `make storage`. The fields of a
StorageClass cannot be changed once it exists: to change one, delete the class by hand first
(`kubectl delete storageclass <name>`; bound volumes and claims keep working, they only carry the
name) and run the phase again.
