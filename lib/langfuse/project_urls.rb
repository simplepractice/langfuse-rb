# frozen_string_literal: true

require "uri"

module Langfuse
  # Build links to resources in the client's project.
  module ProjectUrls
    # Generate URL for viewing a trace in Langfuse UI
    #
    # @param trace_id [String] The trace ID (hex-encoded, 32 characters)
    # @return [String, nil] URL to view the trace, or nil if project ID unavailable
    #
    # @example
    #   url = client.trace_url("abc123...")
    #   puts "View trace at: #{url}"
    def trace_url(trace_id)
      project_url("traces/#{trace_id}")
    end

    # Generate a link to experiment results in the Langfuse UI.
    #
    # @param experiment_id [String] Resolved experiment ID
    # @return [String, nil] Results URL, or nil if the project ID is unavailable
    # @raise [TypeError] if the ID is not a string
    def experiment_url(experiment_id)
      project_url("experiments/results?baseline=#{URI.encode_uri_component(experiment_id)}")
    end

    # Generate URL for viewing a dataset in Langfuse UI
    #
    # @param dataset_id [String] The dataset ID
    # @return [String, nil] URL to view the dataset, or nil if project ID unavailable
    def dataset_url(dataset_id)
      project_url("datasets/#{dataset_id}")
    end

    # Generate URL for viewing a dataset run in Langfuse UI
    #
    # @param dataset_id [String] The dataset ID
    # @param dataset_run_id [String] The dataset run ID
    # @return [String, nil] URL to view the dataset run, or nil if project ID unavailable
    def dataset_run_url(dataset_id:, dataset_run_id:)
      project_url("datasets/#{dataset_id}/runs/#{dataset_run_id}")
    end

    private

    # Build a project-scoped URL, returning nil if project ID is unavailable
    def project_url(path)
      pid = project_id
      return nil unless pid

      "#{config.base_url}/project/#{pid}/#{path}"
    end
  end
end
