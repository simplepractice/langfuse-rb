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

    it "warns once and uses the default for an invalid OTLP byte limit variable" do
      %w[0 -1 -67108864 1.5 abc 1e3].each do |raw|
        ENV["LANGFUSE_OTEL_MAX_BATCH_SIZE_BYTES"] = raw
        logger = instance_double(Logger, debug: nil, info: nil, warn: nil, error: nil)
        config = byte_limit_config(logger)

        expect { config.validate! }.not_to raise_error
        expect { config.validate_tracing! }.not_to raise_error
        expect(config.otel_max_batch_size_bytes).to eq(64 * 1024 * 1024)
        expect(logger).to have_received(:warn).once.with(
          "Langfuse ignored LANGFUSE_OTEL_MAX_BATCH_SIZE_BYTES because it requires a positive Integer. " \
          "Using the default of 67108864 bytes."
        )
      end
    ensure
      clear_environment
    end

    it "uses the default OTLP byte limit for an empty value without a warning" do
      ENV["LANGFUSE_OTEL_MAX_BATCH_SIZE_BYTES"] = ""
      logger = instance_double(Logger, debug: nil, info: nil, warn: nil, error: nil)

      expect(byte_limit_config(logger).otel_max_batch_size_bytes).to eq(64 * 1024 * 1024)
      expect(logger).not_to have_received(:warn)
    ensure
      clear_environment
    end

    it "warns once and uses the default for an invalid configured OTLP byte limit" do
      [0, -1, 1.5, "1024", true, :large].each do |invalid|
        logger = instance_double(Logger, debug: nil, info: nil, warn: nil, error: nil)
        config = byte_limit_config(logger)
        config.otel_max_batch_size_bytes = invalid

        expect { Langfuse::Client.new(config) }.not_to raise_error
        expect { config.validate_tracing! }.not_to raise_error
        expect(config.otel_max_batch_size_bytes).to eq(64 * 1024 * 1024)
        expect(logger).to have_received(:warn).once.with(
          /\ALangfuse ignored otel_max_batch_size_bytes because it requires a positive Integer/
        )
      end
    end

    it "lets a formatter read the restored limit without exposing the rejected value" do
      output = StringIO.new
      logger = Logger.new(output)
      config = byte_limit_config(logger)
      logger.formatter = ->(_, _, _, message) { "#{config.otel_max_batch_size_bytes} #{message}\n" }
      config.otel_max_batch_size_bytes = "private-value"

      expect { Langfuse::Client.new(config) }.not_to raise_error
      expect(output.string.lines.grep(/Langfuse ignored/).size).to eq(1)
      expect(output.string).to include("67108864 Langfuse ignored otel_max_batch_size_bytes")
      expect(output.string).not_to include("private-value")
    end

    it "treats a nil OTLP byte limit as the default without a warning" do
      logger = instance_double(Logger, debug: nil, info: nil, warn: nil, error: nil)
      config = byte_limit_config(logger)
      config.otel_max_batch_size_bytes = nil

      expect(config.otel_max_batch_size_bytes).to eq(64 * 1024 * 1024)
      expect(logger).not_to have_received(:warn)
    end

    it "warns again only after a new invalid OTLP byte limit is assigned" do
      logger = instance_double(Logger, debug: nil, info: nil, warn: nil, error: nil)
      config = byte_limit_config(logger)
      config.otel_max_batch_size_bytes = 0
      3.times { config.otel_max_batch_size_bytes }
      config.otel_max_batch_size_bytes = 2048
      expect(config.otel_max_batch_size_bytes).to eq(2048)
      config.otel_max_batch_size_bytes = -2
      3.times { config.validate_tracing! }

      expect(logger).to have_received(:warn).twice
    end

    it "reports an invalid OTLP byte limit once across concurrent readers" do
      logger = instance_double(Logger, debug: nil, info: nil, warn: nil, error: nil)
      config = byte_limit_config(logger)
      config.otel_max_batch_size_bytes = 0

      limits = Array.new(8) { Thread.new { config.otel_max_batch_size_bytes } }.map(&:value)

      expect(limits.uniq).to eq([64 * 1024 * 1024])
      expect(logger).to have_received(:warn).once
    end

    def byte_limit_config(logger)
      described_class.new do |candidate|
        candidate.public_key = "pk_test_123"
        candidate.secret_key = "sk_test_456"
        candidate.logger = logger
      end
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
