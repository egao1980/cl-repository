# Inspect the parsed publish job so comments and examples cannot satisfy the check.
require "yaml"

steps = YAML.safe_load(STDIN.read).fetch("jobs").fetch("publish").fetch("steps")
checkouts = steps.select { |step| step.fetch("uses", "").downcase.start_with?("actions/checkout@") }
abort "publish-source.yml must have exactly one checkout step" unless checkouts.size == 1

checkout = checkouts.first
unless checkout.fetch("uses").match?(/\Aactions\/checkout@[0-9a-f]{40}\z/)
  abort "Pin actions/checkout in publish-source.yml to a full upstream commit SHA"
end
unless checkout.dig("with", "ref") == '${{ inputs.ref }}'
  abort "Pass the caller's inputs.ref to actions/checkout in publish-source.yml"
end
