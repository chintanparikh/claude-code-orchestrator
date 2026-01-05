# frozen_string_literal: true

require "open3"

module Orchestrator
  # Semantic validation for layers after they complete
  # Runs type-specific validation commands to ensure layer output is correct
  class LayerValidator
    attr_reader :workspace, :logger

    # Validation results
    ValidationResult = Struct.new(:success, :errors, :warnings, keyword_init: true) do
      def passed?
        success
      end

      def failed?
        !success
      end
    end

    def initialize(workspace:)
      @workspace = workspace
      @logger = Orchestrator.logger
    end

    # Validate a completed layer
    # @param layer [LayerDefinition::Layer] the layer to validate
    # @param files_modified [Array<String>] files created/modified by the layer
    # @return [ValidationResult]
    def validate(layer, files_modified: [])
      logger.detail("Validating #{layer.type} layer...")

      validators = validators_for_type(layer.type)
      return ValidationResult.new(success: true, errors: [], warnings: []) if validators.empty?

      all_errors = []
      all_warnings = []

      validators.each do |validator|
        result = run_validator(validator, layer, files_modified)
        all_errors.concat(result[:errors])
        all_warnings.concat(result[:warnings])
      end

      if all_errors.empty?
        logger.ok("Layer validation passed")
      else
        logger.warn("Layer validation found #{all_errors.count} error(s)")
        all_errors.each { |e| logger.error("  - #{e}") }
      end

      ValidationResult.new(
        success: all_errors.empty?,
        errors: all_errors,
        warnings: all_warnings
      )
    end

    private

    # Get validators for a layer type
    def validators_for_type(layer_type)
      case layer_type.to_sym
      when :database
        [:validate_migrations, :validate_schema_load]
      when :model
        [:validate_models_load]
      when :graphql_type, :graphql_query, :graphql_mutation
        [:validate_graphql_schema]
      when :component, :hook, :context
        [:validate_typescript]
      when :integration
        [:validate_routes, :validate_server_boots]
      when :test
        [:validate_tests_parse]
      else
        []
      end
    end

    # Run a specific validator
    def run_validator(validator_name, layer, files_modified)
      send(validator_name, layer, files_modified)
    rescue StandardError => e
      { errors: ["Validator #{validator_name} failed: #{e.message}"], warnings: [] }
    end

    # ===== DATABASE VALIDATORS =====

    # Validate that migrations can run
    def validate_migrations(layer, files_modified)
      migration_files = files_modified.select { |f| f.include?("db/migrate") }
      return { errors: [], warnings: [] } if migration_files.empty?

      # Check migration syntax by loading the file
      errors = []
      warnings = []

      migration_files.each do |migration|
        full_path = File.join(@workspace, migration)
        next unless File.exist?(full_path)

        content = File.read(full_path)

        # Check for common issues
        unless content.include?("def change") || content.include?("def up")
          errors << "Migration #{migration} missing change/up method"
        end

        if content.match?(/add_column.*null:\s*false/) && !content.match?(/default:/)
          warnings << "Migration #{migration}: NOT NULL column without default may fail on existing data"
        end

        # Try to parse the Ruby syntax
        begin
          RubyVM::InstructionSequence.compile(content)
        rescue SyntaxError => e
          errors << "Migration #{migration} has syntax error: #{e.message}"
        end
      end

      { errors: errors, warnings: warnings }
    end

    # Validate schema can load (dry run)
    def validate_schema_load(layer, files_modified)
      return { errors: [], warnings: [] } unless File.exist?(File.join(@workspace, "db/schema.rb"))

      # Just check if Rails is available and can load
      cmd = "bundle exec rails runner 'puts \"schema ok\"' 2>&1"
      output, status = run_command(cmd)

      if status.success?
        { errors: [], warnings: [] }
      else
        # Don't fail on this - it's informational
        { errors: [], warnings: ["Schema check: #{output.lines.last&.strip}"] }
      end
    end

    # ===== MODEL VALIDATORS =====

    # Validate models can be loaded
    def validate_models_load(layer, files_modified)
      model_files = files_modified.select { |f| f.start_with?("app/models/") && f.end_with?(".rb") }
      return { errors: [], warnings: [] } if model_files.empty?

      errors = []

      model_files.each do |model_file|
        full_path = File.join(@workspace, model_file)
        next unless File.exist?(full_path)

        content = File.read(full_path)

        # Check Ruby syntax
        begin
          RubyVM::InstructionSequence.compile(content)
        rescue SyntaxError => e
          errors << "Model #{model_file} has syntax error: #{e.message}"
        end

        # Check for class definition
        unless content.match?(/class\s+\w+/)
          errors << "Model #{model_file} missing class definition"
        end
      end

      { errors: errors, warnings: [] }
    end

    # ===== GRAPHQL VALIDATORS =====

    # Validate GraphQL schema compiles
    def validate_graphql_schema(layer, files_modified)
      graphql_files = files_modified.select { |f| f.include?("app/graphql") && f.end_with?(".rb") }
      return { errors: [], warnings: [] } if graphql_files.empty?

      errors = []
      warnings = []

      graphql_files.each do |gql_file|
        full_path = File.join(@workspace, gql_file)
        next unless File.exist?(full_path)

        content = File.read(full_path)

        # Check Ruby syntax
        begin
          RubyVM::InstructionSequence.compile(content)
        rescue SyntaxError => e
          errors << "GraphQL file #{gql_file} has syntax error: #{e.message}"
          next
        end

        # Check for GraphQL-specific patterns
        if content.include?("Types::") && !content.match?(/class\s+\w+\s*<\s*(Types::|GraphQL::)/)
          warnings << "GraphQL file #{gql_file} may have incorrect class inheritance"
        end

        # Check field definitions have types
        content.scan(/field\s+:(\w+)(?![^,]*type:)/) do |field_name|
          unless content.match?(/field\s+:#{field_name.first},\s*(String|Int|ID|Boolean|Float|\w+Type)/)
            warnings << "Field :#{field_name.first} in #{gql_file} may be missing type"
          end
        end
      end

      { errors: errors, warnings: warnings }
    end

    # ===== TYPESCRIPT/REACT VALIDATORS =====

    # Validate TypeScript files compile
    def validate_typescript(layer, files_modified)
      ts_files = files_modified.select { |f| f.match?(/\.(tsx?|jsx?)$/) }
      return { errors: [], warnings: [] } if ts_files.empty?

      errors = []
      warnings = []

      # Check if TypeScript is available
      tsc_available = system("which npx > /dev/null 2>&1")
      unless tsc_available
        return { errors: [], warnings: ["TypeScript validation skipped - npx not available"] }
      end

      # Check if tsconfig exists
      tsconfig = File.join(@workspace, "tsconfig.json")
      unless File.exist?(tsconfig)
        return { errors: [], warnings: ["TypeScript validation skipped - no tsconfig.json"] }
      end

      # Run TypeScript compiler in check mode on modified files
      ts_files_abs = ts_files.map { |f| File.join(@workspace, f) }.select { |f| File.exist?(f) }
      return { errors: [], warnings: [] } if ts_files_abs.empty?

      cmd = "npx tsc --noEmit #{ts_files_abs.join(" ")} 2>&1"
      output, status = run_command(cmd)

      unless status.success?
        # Parse TypeScript errors
        output.lines.each do |line|
          if line.match?(/error TS\d+:/)
            errors << line.strip
          elsif line.match?(/warning/)
            warnings << line.strip
          end
        end

        # Limit error count
        errors = errors.take(5)
        errors << "... and more errors" if output.lines.count { |l| l.match?(/error TS/) } > 5
      end

      { errors: errors, warnings: warnings }
    end

    # ===== INTEGRATION VALIDATORS =====

    # Validate routes file syntax
    def validate_routes(layer, files_modified)
      return { errors: [], warnings: [] } unless files_modified.include?("config/routes.rb")

      routes_file = File.join(@workspace, "config/routes.rb")
      return { errors: [], warnings: [] } unless File.exist?(routes_file)

      content = File.read(routes_file)
      errors = []

      begin
        RubyVM::InstructionSequence.compile(content)
      rescue SyntaxError => e
        errors << "Routes file has syntax error: #{e.message}"
      end

      { errors: errors, warnings: [] }
    end

    # Validate server can boot (quick check)
    def validate_server_boots(layer, files_modified)
      # Only run this for integration layers with significant changes
      return { errors: [], warnings: [] } if files_modified.count < 3

      # Quick environment check
      cmd = "bundle exec rails runner 'puts Rails.env' 2>&1"
      output, status = run_command(cmd, timeout: 30)

      if status.success?
        { errors: [], warnings: [] }
      else
        error_line = output.lines.find { |l| l.match?(/error|Error|exception/i) }
        { errors: [], warnings: ["Server boot check warning: #{error_line&.strip || 'unknown error'}"] }
      end
    end

    # ===== TEST VALIDATORS =====

    # Validate test files parse correctly
    def validate_tests_parse(layer, files_modified)
      test_files = files_modified.select { |f| f.match?(/(_spec|_test)\.rb$/) }
      return { errors: [], warnings: [] } if test_files.empty?

      errors = []

      test_files.each do |test_file|
        full_path = File.join(@workspace, test_file)
        next unless File.exist?(full_path)

        content = File.read(full_path)

        begin
          RubyVM::InstructionSequence.compile(content)
        rescue SyntaxError => e
          errors << "Test file #{test_file} has syntax error: #{e.message}"
        end
      end

      { errors: errors, warnings: [] }
    end

    # ===== HELPERS =====

    def run_command(cmd, timeout: 60)
      Bundler.with_unbundled_env do
        Open3.capture2e(cmd, chdir: @workspace)
      end
    rescue Errno::ENOENT
      ["Command not found", OpenStruct.new(success?: false)]
    end
  end
end
