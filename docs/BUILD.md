Quick and dirty build instructions

## Manual build instructions

### Preparing the build

Make sure you have `git` installed.
```
git clone
cd vmsync
```

### Testing

Make sure you have `golang` instaled.
The following command checks for language inconsistencies and launches all tests
```
go vet ./... && go test -race -count 4 ./...
```

### Building

Output all binaries to `./dist` folder
```
go build -o ./dist/vmsync ./cmd/vmsync/ && go build -o ./dist/vmsync-agent ./cmd/vmsync-agent/ && CGO_ENABLED=0 go build -o ./dist/vmsync-bridge-helper ./cmd/vmsync-bridge-helper/
```

## Packaging builds (example for RHEL)

We currerntly use podman to download a RHEL/Debian compilation environment.
Current target list can be found in Makefile.

We simpy need to run `make` to trigger a podman build that will then export an RPM/DEB package into `./dist` folder
```
make rocky_101
bash contrib/packaging/build.sh vmsync_rocky_10.1_x86_64
```
