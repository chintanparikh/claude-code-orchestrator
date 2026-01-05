# frozen_string_literal: true

module Orchestrator
  class State
    attr_reader :file_path

    DEFAULT_STATE = {
      "current_feature_index" => 0,
      "current_layer" => 0,
      "features_total" => 0,
      "features_completed" => [],
      "features_failed" => [],
      "layers_completed" => {},
      "layer_outputs" => {},
      "low_confidence_layers" => [],
      "status" => "initializing"
    }.freeze

    def initialize(file_path: nil, config: nil)
      config ||= Orchestrator.config
      @file_path = file_path || config.state_file
      @data = load_or_initialize
    end

    def [](key)
      @data[key.to_s]
    end

    def []=(key, value)
      @data[key.to_s] = value
      save
    end

    def status
      @data["status"]
    end

    def status=(value)
      @data["status"] = value
      save
    end

    def current_feature_index
      @data["current_feature_index"]
    end

    def current_feature_index=(value)
      @data["current_feature_index"] = value
      save
    end

    def current_layer
      @data["current_layer"]
    end

    def current_layer=(value)
      @data["current_layer"] = value
      save
    end

    def features_completed
      @data["features_completed"]
    end

    def features_failed
      @data["features_failed"]
    end

    alias failed_features features_failed

    def features
      @data["features"] || []
    end

    def features=(list)
      @data["features"] = list
      @data["features_total"] = list.count
      save
    end

    def completed_layers
      @data["layers_completed"]
    end

    def in_progress?
      @data["status"] == "in_progress" || @data["features_total"].to_i.positive?
    end

    def features_pending_layer(layer, all_feature_ids)
      all_feature_ids.reject do |feature_id|
        completed = @data["layers_completed"][feature_id] || []
        completed.include?(layer)
      end
    end

    def mark_feature_completed(feature_id)
      @data["features_completed"] << feature_id unless @data["features_completed"].include?(feature_id)
      save
    end

    def mark_feature_failed(feature_id)
      @data["features_failed"] << feature_id unless @data["features_failed"].include?(feature_id)
      save
    end

    def mark_layer_completed(feature_id, layer)
      @data["layers_completed"][feature_id] ||= []
      @data["layers_completed"][feature_id] << layer unless @data["layers_completed"][feature_id].include?(layer)
      save
    end

    def layer_completed?(feature_id, layer)
      @data["layers_completed"].dig(feature_id, layer) || false
    end

    # Store layer output for progressive context building
    def store_layer_output(feature_id, layer_index, output_hash)
      @data["layer_outputs"][feature_id] ||= {}
      @data["layer_outputs"][feature_id][layer_index.to_s] = output_hash
      save
    end

    # Get layer output
    def get_layer_output(feature_id, layer_index)
      @data["layer_outputs"].dig(feature_id, layer_index.to_s)
    end

    # Get all layer outputs for a feature
    def get_feature_layer_outputs(feature_id)
      @data["layer_outputs"][feature_id] || {}
    end

    # Track low confidence layers for review
    def mark_low_confidence(feature_id, layer_index, confidence)
      key = "#{feature_id}:#{layer_index}"
      entry = { feature_id: feature_id, layer_index: layer_index, confidence: confidence }
      @data["low_confidence_layers"] << entry unless @data["low_confidence_layers"].any? { |e| e["feature_id"] == feature_id && e["layer_index"] == layer_index }
      save
    end

    # Get all low confidence layers
    def low_confidence_layers
      @data["low_confidence_layers"] || []
    end

    def reset!
      @data = DEFAULT_STATE.dup
      @data["features_completed"] = []
      @data["features_failed"] = []
      @data["layers_completed"] = {}
      @data["layer_outputs"] = {}
      @data["low_confidence_layers"] = []
      save
    end

    def save
      File.write(@file_path, JSON.pretty_generate(@data))
    end

    alias save! save

    def to_h
      @data.dup
    end

    private

    def load_or_initialize
      if File.exist?(@file_path)
        data = JSON.parse(File.read(@file_path))
        # Ensure new fields exist for backwards compatibility
        data["layer_outputs"] ||= {}
        data["low_confidence_layers"] ||= []
        data
      else
        data = DEFAULT_STATE.dup
        data["features_completed"] = []
        data["features_failed"] = []
        data["layers_completed"] = {}
        data["layer_outputs"] = {}
        data["low_confidence_layers"] = []
        File.write(@file_path, JSON.pretty_generate(data))
        data
      end
    rescue JSON::ParserError
      DEFAULT_STATE.dup
    end
  end
end
