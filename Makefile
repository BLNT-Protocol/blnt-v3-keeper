.PHONY: check

check:
	bash -n scripts/v3-pool-keeper.sh
	shellcheck scripts/v3-pool-keeper.sh
	jq empty deployments/mainnet-v3-keeper.json
	test "$$(jq -r '.schema_version' deployments/mainnet-v3-keeper.json)" = "1"
