.PHONY: check

check:
	bash -n scripts/v3-pool-keeper.sh scripts/test-keeper-recovery.sh
	shellcheck scripts/v3-pool-keeper.sh scripts/test-keeper-recovery.sh
	bash scripts/test-keeper-recovery.sh
	jq empty deployments/mainnet-v3-keeper.json
	test "$$(jq -r '.schema_version' deployments/mainnet-v3-keeper.json)" = "1"
