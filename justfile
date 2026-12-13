default:
	just --list

check:
	nix flake check "path:{{justfile_directory()}}" --print-build-logs

check-local:
	nix flake check "path:{{justfile_directory()}}" --print-build-logs --builders ''

check-remote *ARGS:
	nix build --no-link "path:{{justfile_directory()}}#checks.x86_64-linux.lean4pkg" "path:{{justfile_directory()}}#checks.x86_64-linux.btcVerified" --print-build-logs --eval-store auto --store 'ssh-ng://surmount-1?remote-program=/etc/surmount/niced-nix-daemon-stdio' {{ARGS}}

dev:
	nix develop "path:{{justfile_directory()}}"
