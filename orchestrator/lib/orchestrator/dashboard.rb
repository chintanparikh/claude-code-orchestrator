# frozen_string_literal: true

require "sinatra/base"
require "json"

module Orchestrator
  class Dashboard < Sinatra::Base
    set :public_folder, File.join(File.dirname(__FILE__), "dashboard", "public")
    set :views, File.join(File.dirname(__FILE__), "dashboard", "views")

    # Enable CORS for API endpoints
    before do
      headers["Access-Control-Allow-Origin"] = "*"
      headers["Access-Control-Allow-Methods"] = "GET, POST, OPTIONS"
      headers["Access-Control-Allow-Headers"] = "Content-Type"
    end

    # Main dashboard page
    get "/" do
      erb :index
    end

    # API: Get all features with their status
    get "/api/features" do
      content_type :json

      features_data = load_features
      state_data = load_state

      return { features: [], error: "No features found" }.to_json unless features_data

      features = features_data["features"].map do |feature|
        {
          id: feature["id"],
          name: feature["name"],
          description: feature["description"],
          depends_on: feature["depends_on"] || [],
          layers: build_layer_status(feature["id"], state_data)
        }
      end

      { features: features }.to_json
    end

    # API: Get the dependency graph (feature-level, simplified)
    get "/api/dag" do
      content_type :json

      features_data = load_features
      return { nodes: [], edges: [] }.to_json unless features_data

      nodes = features_data["features"].map do |feature|
        {
          id: feature["id"],
          name: feature["name"],
          description: feature["description"]
        }
      end

      edges = []
      features_data["features"].each do |feature|
        (feature["depends_on"] || []).each do |dep_id|
          edges << { from: dep_id, to: feature["id"] }
        end
      end

      { nodes: nodes, edges: edges }.to_json
    end

    # API: Get the full execution DAG (layer x feature)
    get "/api/dag/full" do
      content_type :json

      features_data = load_features
      state_data = load_state
      return { nodes: [], edges: [] }.to_json unless features_data

      layers_completed = state_data&.dig("layers_completed") || {}
      total_layers = 6

      nodes = []
      edges = []

      # Create nodes for each (feature, layer) pair
      features_data["features"].each do |feature|
        feature_id = feature["id"]
        completed_layers = layers_completed[feature_id] || []

        (0...total_layers).each do |layer|
          node_id = "#{feature_id}:#{layer}"
          status = completed_layers.include?(layer) ? "completed" : "pending"

          nodes << {
            id: node_id,
            feature_id: feature_id,
            feature_name: feature["name"],
            layer: layer,
            status: status
          }

          # Edge: previous layer of same feature -> this layer
          if layer > 0
            edges << { from: "#{feature_id}:#{layer - 1}", to: node_id, type: "layer" }
          end
        end

        # Edges: same layer of dependencies -> this feature's layer
        (feature["depends_on"] || []).each do |dep_id|
          (0...total_layers).each do |layer|
            edges << { from: "#{dep_id}:#{layer}", to: "#{feature_id}:#{layer}", type: "dependency" }
          end
        end
      end

      { nodes: nodes, edges: edges, total_layers: total_layers }.to_json
    end

    # API: Get current execution state
    get "/api/state" do
      content_type :json

      state = load_state
      return { error: "No state found" }.to_json unless state

      {
        status: state["status"] || "idle",
        current_layer: state["current_layer"],
        features: state["features"] || [],
        completed_layers: state["layers_completed"] || state["completed_layers"] || {},
        failed_features: state["features_failed"] || state["failed_features"] || [],
        started_at: state["started_at"],
        updated_at: state["updated_at"]
      }.to_json
    end

    # API: Get code review results
    get "/api/reviews" do
      content_type :json

      reviews_dir = File.join(config_memory_dir, "code_reviews")
      return { reviews: [] }.to_json unless File.directory?(reviews_dir)

      reviews = Dir.glob(File.join(reviews_dir, "*.json")).map do |file|
        JSON.parse(File.read(file))
      rescue JSON::ParserError
        nil
      end.compact

      { reviews: reviews }.to_json
    end

    # API: Get feature spec
    get "/api/features/:id/spec" do
      content_type :json

      spec_file = File.join(config_memory_dir, "feature_specs", "#{params[:id]}.md")
      if File.exist?(spec_file)
        { spec: File.read(spec_file) }.to_json
      else
        { error: "Spec not found" }.to_json
      end
    end

    private

    def config_memory_dir
      ENV["ORCHESTRATOR_MEMORY_DIR"] || File.expand_path("../../../memory", File.dirname(__FILE__))
    end

    def load_features
      features_file = File.join(config_memory_dir, "features.json")
      return nil unless File.exist?(features_file)

      JSON.parse(File.read(features_file))
    rescue JSON::ParserError
      nil
    end

    def load_state
      state_file = File.join(config_memory_dir, "state.json")
      return nil unless File.exist?(state_file)

      JSON.parse(File.read(state_file))
    rescue JSON::ParserError
      nil
    end

    def build_layer_status(feature_id, state_data)
      return {} unless state_data

      # Support both key names (layers_completed is the actual key in state.json)
      layers_completed = state_data["layers_completed"] || state_data["completed_layers"] || {}
      completed = layers_completed[feature_id] || []

      failed_features = state_data["features_failed"] || state_data["failed_features"] || []

      layer_names = {
        0 => "Database & Models",
        1 => "GraphQL Types & Queries",
        2 => "GraphQL Mutations",
        3 => "React Components",
        4 => "Integration & Polish",
        5 => "QA & Testing"
      }

      layer_names.map do |num, name|
        status = if completed.include?(num)
                   "completed"
                 elsif failed_features.include?(feature_id)
                   "failed"
                 else
                   "pending"
                 end

        { layer: num, name: name, status: status }
      end
    end
  end
end
