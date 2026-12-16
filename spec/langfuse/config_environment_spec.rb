# frozen_string_literal: true

RSpec.describe Langfuse::Config do
  describe "environment defaults" do
    it "reads timeout, batching, and debug settings" do
      ENV["LANGFUSE_TIMEOUT"] = "9"
      ENV["LANGFUSE_FLUSH_AT"] = "25"
      ENV["LANGFUSE_OTEL_MAX_BATCH_SIZE_BYTES"] = "1024"
      ENV["LANGFUSE_FLUSH_INTERVAL"] = "1.5"
      ENV["LANGFUSE_DEBUG"] = "true"
      debug_logger = Logger.new(StringIO.new, level: Logger::DEBUG)
      allow(Logger).to receive(:new).with($stdout, level: Logger::DEBUG).and_return(debug_logger)

      config = described_class.new

      expect(config.timeout).to eq(9)
      expect(config.batch_size).to eq(25)
      expect(config.otel_max_batch_size_bytes).to eq(1024)
      expect(config.flush_interval).to eq(1.5)
      expect(config.logger).to equal(debug_logger)
    ensure
      clear_environment
    end

    it "prefers explicit Ruby settings" do
      ENV["LANGFUSE_TIMEOUT"] = "9"
      ENV["LANGFUSE_FLUSH_AT"] = "25"
      ENV["LANGFUSE_OTEL_MAX_BATCH_SIZE_BYTES"] = "1024"
      ENV["LANGFUSE_FLUSH_INTERVAL"] = "1.5"
      ENV["LANGFUSE_DEBUG"] = "true"

      config = described_class.new do |candidate|
        candidate.timeout = 12
        candidate.batch_size = 30
        candidate.otel_max_batch_size_bytes = 4096
        candidate.flush_interval = 2
        candidate.logger = Logger.new(StringIO.new, level: Logger::ERROR)
      end

      expect(config.timeout).to eq(12)
      expect(config.batch_size).to eq(30)
      expect(config.otel_max_batch_size_bytes).to eq(4096)
      expect(config.flush_interval).to eq(2)
      expect(config.logger.level).to eq(Logger::ERROR)
    ensure
      clear_environment
    end

    it "does not change the Rails logger level when debug logging is enabled" do
      ENV["LANGFUSE_DEBUG"] = "true"
      rails_logger = Logger.new(StringIO.new, level: Logger::WARN)
      debug_logger = Logger.new(StringIO.new, level: Logger::DEBUG)
      stub_const("Rails", Class.new)
      allow(Rails).to receive_messages(respond_to?: true, logger: rails_logger)
      allow(Logger).to receive(:new).with($stdout, level: Logger::DEBUG).and_return(debug_logger)

      config = described_class.new

      expect(config.logger).to equal(debug_logger)
      expect(rails_logger.level).to eq(Logger::WARN)
    ensure
      clear_environment
    end

    it "raises ConfigurationError for non-numeric values" do
      invalid_values = {
        "LANGFUSE_TIMEOUT" => "slow",
        "LANGFUSE_FLUSH_AT" => "many",
        "LANGFUSE_OTEL_MAX_BATCH_SIZE_BYTES" => "1.5",
        "LANGFUSE_FLUSH_INTERVAL" => "often"
      }

      invalid_values.each do |key, value|
        ENV[key] = value

        expect { described_class.new }.to raise_error(Langfuse::ConfigurationError, /#{key}/)

        ENV.delete(key)
      end
    ensure
      clear_environment
    end

    it "reads a zero or negative OTLP byte limit and rejects it in tracing validation" do
      %w[0 -1 -67108864].each do |raw|
        ENV["LANGFUSE_OTEL_MAX_BATCH_SIZE_BYTES"] = raw
        config = described_class.new do |candidate|
          candidate.public_key = "pk_test_123"
          candidate.secret_key = "sk_test_456"
        end

        expect(config.otel_max_batch_size_bytes).to eq(Integer(raw))
        expect { config.validate_tracing! }.to raise_error(
          Langfuse::ConfigurationError, "otel_max_batch_size_bytes must be a positive Integer"
        )
      end
    ensure
      clear_environment
    end

    it "uses the default OTLP byte limit for an empty value" do
      ENV["LANGFUSE_OTEL_MAX_BATCH_SIZE_BYTES"] = ""

      expect(described_class.new.otel_max_batch_size_bytes).to eq(64 * 1024 * 1024)
    ensure
      clear_environment
    end

    def clear_environment
      %w[
        LANGFUSE_TIMEOUT
        LANGFUSE_FLUSH_AT
        LANGFUSE_OTEL_MAX_BATCH_SIZE_BYTES
        LANGFUSE_FLUSH_INTERVAL
        LANGFUSE_DEBUG
      ].each { |key| ENV.delete(key) }
    end
  end
end
