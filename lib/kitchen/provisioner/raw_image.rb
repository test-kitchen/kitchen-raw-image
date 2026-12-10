# frozen_string_literal: true

require "kitchen/provisioner/shell"

module Kitchen
  module Provisioner
    class RawImage < Kitchen::Provisioner::Shell
      plugin_version "0.1.0"
      kitchen_provisioner_api_version 2
      default_config :root_path, "/run/kitchen/work"
      default_config :sudo, false

      def call(state)
        instance.driver.converge_image(state) { super }
      end
    end
  end
end
