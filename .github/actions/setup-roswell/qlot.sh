# Source in the Ubuntu jobs that use qlfile. A warm Roswell cache can still
# have an older Qlot which drops (:feature ... (:version ...)) deps (#473).
source .github/actions/setup-roswell/fetch.sh
qlot_archive="$(fetch https://github.com/fukamachi/qlot/releases/download/1.8.7/qlot-1.8.7.tar.gz qlot-1.8.7.tar.gz)"
printf '%s  %s\n' fbfcbfaceff3935d509a45e41c1913ae8d31857cf75b8f52c32435a2179c086f "$qlot_archive" | sha256sum -c -
tar -xzf "$qlot_archive" -C "$RUNNER_TEMP"
export PATH="$RUNNER_TEMP/qlot/bin:$PATH"
echo "$RUNNER_TEMP/qlot/bin" >> "$GITHUB_PATH"
