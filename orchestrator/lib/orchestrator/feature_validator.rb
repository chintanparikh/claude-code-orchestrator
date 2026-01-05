# frozen_string_literal: true

module Orchestrator
  # Validates feature decomposition with the user before continuing
  # Allows users to approve, modify, or request re-decomposition
  class FeatureValidator
    attr_reader :config, :logger

    def initialize(config: nil)
      @config = config || Orchestrator.config
      @logger = Orchestrator.logger
      @validation_file = File.join(@config.memory_dir, "feature_validation.json")
      @response_file = File.join(@config.memory_dir, "feature_validation_response.json")
    end

    # Check if validation has been completed
    def validated?
      return false unless File.exist?(@response_file)

      response = JSON.parse(File.read(@response_file))
      %w[approve modify].include?(response["decision"])
    rescue StandardError
      false
    end

    # Check if we're waiting for user response
    def pending?
      File.exist?(@validation_file) && !File.exist?(@response_file)
    end

    # Request validation from user
    # Returns :continue if already validated, :exit if waiting for user
    def request_validation(features_data)
      # Already validated
      if validated?
        logger.info("Features already validated, continuing...")
        return :continue
      end

      # Check for pending response
      if File.exist?(@response_file)
        return process_response(features_data)
      end

      # Generate validation request
      write_validation_file(features_data)
      output_validation_request

      :exit
    end

    # Process user's response
    # Returns :continue, :regenerate, or :exit
    def process_response(features_data)
      unless File.exist?(@response_file)
        logger.warn("No validation response found")
        return :exit
      end

      response = JSON.parse(File.read(@response_file))
      decision = response["decision"]

      case decision
      when "approve"
        logger.ok("Features approved by user")
        :continue
      when "modify"
        apply_modifications(features_data, response["modifications"] || [])
        logger.ok("Features modified per user request")
        :continue
      when "regenerate"
        feedback = response["feedback"]
        logger.info("User requested feature regeneration")
        logger.detail("Feedback: #{feedback}") if feedback
        cleanup_for_regeneration
        :regenerate
      else
        logger.warn("Unknown validation decision: #{decision}")
        :exit
      end
    rescue JSON::ParserError => e
      logger.error("Failed to parse validation response: #{e.message}")
      :exit
    end

    # Apply user's modifications to features
    def apply_modifications(features_data, modifications)
      return if modifications.empty?

      features = features_data["features"]

      modifications.each do |mod|
        case mod["action"]
        when "remove"
          features.reject! { |f| f["id"] == mod["feature_id"] }
          logger.detail("Removed feature: #{mod["feature_id"]}")
        when "edit"
          feature = features.find { |f| f["id"] == mod["feature_id"] }
          if feature && mod["changes"]
            mod["changes"].each do |key, value|
              feature[key] = value
            end
            logger.detail("Edited feature: #{mod["feature_id"]}")
          end
        when "add"
          if mod["feature"]
            features << mod["feature"]
            logger.detail("Added feature: #{mod["feature"]["id"]}")
          end
        end
      end

      # Update depends_on references for removed features
      removed_ids = modifications.select { |m| m["action"] == "remove" }.map { |m| m["feature_id"] }
      features.each do |f|
        f["depends_on"]&.reject! { |dep| removed_ids.include?(dep) }
      end

      # Save modified features
      File.write(@config.features_file, JSON.pretty_generate(features_data))
      logger.ok("Saved modified features")
    end

    private

    def write_validation_file(features_data)
      features = features_data["features"]

      summary = {
        total_features: features.count,
        total_layers: features.sum { |f| f["layers"]&.count || 0 },
        feature_list: features.map do |f|
          {
            id: f["id"],
            name: f["name"],
            description: f["description"],
            depends_on: f["depends_on"] || [],
            layer_count: f["layers"]&.count || 0
          }
        end
      }

      validation_data = {
        status: "pending",
        features: features_data,
        summary: summary,
        generated_at: Time.now.iso8601
      }

      File.write(@validation_file, JSON.pretty_generate(validation_data))
      logger.file("Validation request saved to: #{@validation_file}")
    end

    def output_validation_request
      logger.info("")
      logger.info("=" * 60)
      logger.info("FEATURE VALIDATION REQUIRED")
      logger.info("=" * 60)
      logger.info("")
      logger.info("Features saved to: #{@validation_file}")
      logger.info("")

      puts ""
      puts "CLAUDE_ACTION_REQUIRED: FEATURE_VALIDATION"
      if @config.instance_id
        puts "Instance: #{@config.instance_id}"
      end
      puts ""
      puts "Please review the proposed features with the user."
      puts "Read the features from: #{@validation_file}"
      puts ""
      puts "Present a SUMMARY to the user showing:"
      puts "  - Feature names and descriptions"
      puts "  - Dependencies between features"
      puts "  - Number of layers per feature"
      puts ""
      puts "Ask the user using AskUserQuestion tool:"
      puts "  1. Approve - Continue with these features"
      puts "  2. Modify - Make specific changes (add/remove/edit features)"
      puts "  3. Regenerate - Start over with feedback"
      puts ""
      puts "Save the response as JSON to: #{@response_file}"
      puts "Format:"
      puts '  {"decision": "approve"}'
      puts "  OR"
      puts '  {"decision": "modify", "modifications": [{"feature_id": "...", "action": "remove"}, ...]}'
      puts "  OR"
      puts '  {"decision": "regenerate", "feedback": "User feedback here..."}'
      puts ""
      if @config.instance_id
        puts "To resume: bundle exec orchestrator run --instance #{@config.instance_id}"
      else
        puts "After saving response, run the orchestrator again to continue."
      end
      puts ""
    end

    def cleanup_for_regeneration
      # Remove features file so decomposition runs again
      File.delete(@config.features_file) if File.exist?(@config.features_file)

      # Keep the response file with feedback for context
      # but mark it as processed
      if File.exist?(@response_file)
        response = JSON.parse(File.read(@response_file))
        response["processed"] = true
        response["processed_at"] = Time.now.iso8601
        File.write(@response_file, JSON.pretty_generate(response))
      end

      # Remove validation file
      File.delete(@validation_file) if File.exist?(@validation_file)
    end
  end
end
