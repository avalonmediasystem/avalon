# Copyright 2011-2026, The Trustees of Indiana University and Northwestern
#   University.  Licensed under the Apache License, Version 2.0 (the "License");
#   you may not use this file except in compliance with the License.
#
# You may obtain a copy of the License at
#
# http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software distributed
#   under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
#   CONDITIONS OF ANY KIND, either express or implied. See the License for the
#   specific language governing permissions and limitations under the License.
# ---  END LICENSE_HEADER BLOCK  ---

# Script for reindexing an Avalon instance into an empty solr instance
#
# This script intends to be rerunnable and more resilient than the rake avalon:reindex task and utilizes a database
# to store information that is used while the script is running and for future runs.
#
# The database connection defaults to the $DATABASE_URL env variable or can be set with the --database option.
# A single table will be createed for this script and can be dropped using the --drop-table option to clean
# out the database prior to running.
#
# There are two phases to this process: identification and reindexing
#
# Identification populates the database with a row for each object to be reindexed.  The source for this information
# can be either a treewalk of the Fedora repository, the OCFL data, or the existing solr instance.  (While the existing solr instance
# is not the system of record it may be the only option if the Fedora instance is too large to be performant and leads
# to timeout issues.  It should also be noted that the fedora treewalk will probably take 100x or more than reading
# from solr. The OCFL datastore should be a middle ground, where it is faster then fedora and more authoritative than solr.)
# If reading from a solr instance set the --read-solr-url option. If reading from ocfl set the --ocfl-root option.
# Reading from ocfl is run in parallel by default so you may include the --parallel-threads option with it. The default is 10 threads.
# The fedora instance used for reading will be the one configured for avalon.  If you need to rerun the identification step and wish
# to skip re-reading the root node you can use the --skip-root-node option.
#
# After the identification step the database should be populated with rows that look like the following:
#
# | id | uri | state | updated_at | state_changed_at |
#
# The state is initialized to 'identified' when a uri is first seen during the fedora treewalk and then set to 'waiting reindex'
# when it has been walked.  When reading from solr, the 'identified' state is skipped and state is initialized to 'waiting reindex'.
#
# The updated_at timestamp comes from fedora/solr and represents the last time the object was modified white the state_changed_at
# timestamp is for when the reindexing script last modified the state of a uri.  The updated_at time is used to avoid duplicate
# entries if this script is run multiple times.
#
# When identifiecation has completed the script will then proceed to reindexing.  The reindexing will happen in the solr
# instance configured by either the $SOLR_URL env variable or the -s option.
# There are a few options for tuning the reindex process:
# The --parallel-indexing option will process the list of uris waiting reindexing in 10 concurrent threads using batches
# configured by the --batch-size option (default 50).
# The --reindex-limit option limits the number of items processed by the script in one run.  This could be useful during testing to
# avoid having to run the whole list of uris waiting reindexing.
#
# During reindexing the state of uris will be updated to either 'processed', 'errored', or 'skipped'.  Uris are 'skipped' if they
# are child objects that are handled specially and indexed when the parent object is indexed.  At this time no error information
# is kept in the database.
#
# When running or re-running the script it can be useful sometimes to target one of the two phases.  The --skip-identification
# and --skip-reindexing options allow running one or the other of the phases.  The --dry-run option is also useful for testing
# or for guaging how long the script will take to run.  Logging can be enabled using the --verbose option.
#
# Delta reindexing (currently only implemented for reading from solr for identification)
#
# Because a single run of the reindexing process can take days there is the likely possiblity that the Avalon instance has been
# modified by creating, deleting, or editing content.  To quickly catch up, this script can be run again with the --delta option.
# This will identify only objects that have been created, modified, or deleted since the last update_at timestamp of the objects
# already processed minus one day.  This should run quickly (< 1 hour).
#
# This script was written for migrating from solr 6 to solr 8/9 with the following process in mind:
# 1. Reindex from solr 6 into new solr 9 instance
# 2. Configure avalon to use new solr 9 instance and restart
# 3. Run reindex delta to read from solr 6 and catch any items that have changed since step 1

require 'optparse'
require 'sequel'

options = {}
OptionParser.new do |parser|
  parser.banner = "Usage: RAILS_ENV=production nohup bundle exec rails r reindex.rb [options] &"

  parser.on("-f", "--force", "Force full reindex") do |f|
    options[:force] = f
  end

  parser.on("--skip-identification", "Skip identification step which walks the Fedora graph") do |si|
    options[:skip_identification] = si
  end

  parser.on("--skip-root-node", "Skip identification step for root node") do |srn|
    options[:skip_root_node] = srn
  end

  parser.on("--skip-reindexing", "Skip reindexing step") do |sr|
    options[:skip_reindexing] = sr
  end

  parser.on("--dry-run", "Perform identification step in memory and reindexing step without writing to Solr") do |dr|
    options[:dry_run] = dr
  end

  parser.on("-s SOLR", "--solr-url SOLR_URL", "The solr connection to use (defaults $SOLR_URL)") do |s|
    options[:solr_url] = s
  end

  parser.on("-d DATABASE", "--database DATABASE", "The database connection url to use (defaults to $DATABASE_URL)") do |d|
    options[:database_url] = d
  end

  parser.on("--drop-table", "Drop reindex database table then exit") do |p|
    options[:prune] = p
  end

  parser.on("--read-solr-url READ_SOLR_URL", "The solr connection to read from for identification instead of fedora") do |rs|
    options[:read_solr_url] = rs
  end

  parser.on("-o", "--ocfl-root PATH", "OCFL root path to read from for identification") do |o|
    options[:ocfl_root] = o
  end

  parser.on("--reindex-limit REINDEX_LIMIT", "Limit reindexing to a set number of items") do |rl|
    options[:reindex_limit] = rl.to_i
  end

  parser.on("--parallel-indexing", "Reindex using paralellism") do |p|
    options[:parallel_indexing] = p
  end

  parser.on("--parallel-threads THREADS", "Number of parallel threads to use for reindexing and OCFL tree walk") do |pt|
    options[:parallel_threads] = pt.to_i
  end

  parser.on("--batch-size SIZE", "Size of batches for indexing (default: 50)") do |bs|
    options[:batch_size] = bs.to_i
  end

  parser.on("--only-models MODELS", "Only index certain models in the order specified by comma-separated list") do |om|
    options[:only_models] = om.split(',').map(&:strip)
  end

  parser.on("--file-fedora-url URL", "Replace fedora url in IndexedFile uri_ss fields (This is not validated so be careful!)") do |ffu|
    options[:file_fedora_url] = ffu
  end

  parser.on("--delta", "Only find changes since last reindexing") do |d|
    options[:delta] = d
  end

  parser.on("-v", "--verbose", "Verbose logging") do |v|
    options[:verbose] = v
  end

  parser.on("--fedora-authentication USER,PASS", Array, 'Credentials to authenticate with Fedora') do |fa|
    raise OptionParser::InvalidArgument, "Fedora username and password must be provided" if fa.length != 2
    options[:fedora_auth] = fa
  end

  parser.on("--solr-authentication USER,PASS", Array, 'Credentials to authenticate with Solr') do |sa|
    raise OptionParser::InvalidArgument, "Solr username and password must be provided" if sa.length != 2
    options[:solr_auth] = sa
  end

  parser.on("--read-solr-authentication USER,PASS", Array, 'Credentials to authenticate with the Solr connection to read from') do |rsa|
    raise OptionParser::InvalidArgument, "Read Solr username and password must be provided" if rsa.length != 2
    options[:read_solr_auth] = rsa
  end

  parser.on("-h", "--help", "Prints this help") do
    puts parser
    exit
  end
end.parse!

# Methods for identification step
class Identification
  attr_reader :items, :options

  def initialize(items, options)
    @items = items
    @options = options
  end

  def execute
    if options[:read_solr_url]
      read_from_solr
    elsif options[:ocfl_root]
      read_from_ocfl
    else
      read_from_fedora
    end

    puts "#{DateTime.now} Finished identifying nodes. #{items.where(state: 'waiting reindex').count} flagged for reindexing." if options[:verbose]
    puts "#{DateTime.now} #{items.where(state: 'waiting deletion').count} flagged for deletion." if options[:verbose] && options[:delta]
  end

  private

  # Fedora Methods
  def read_from_fedora
    configure_http

    retrieve_root_node unless options[:skip_root_node]

    # Iteratively walk through the graph
    while items.where(state: "identified").count.positive?
      puts "#{DateTime.now} Recursing down the graph..." if options[:verbose]
      items.where(state: "identified").map(:uri).each do |uri|
        tree_walk(uri)
      rescue Exception => e
        puts "#{DateTime.now} Error reading #{uri}: #{e.message}"
      end
    end
  end

  def configure_http
    require 'httpx'
    @http = HTTPX.plugin(:stream)
    @http = @http.plugin(:basic_auth).basic_auth(*options[:fedora_auth]) if options[:fedora_auth]
    @http = @http.with(headers: { "prefer" => "return=representation; include=\"http://www.w3.org/ns/ldp#PreferContainment\"; omit=\"http://www.w3.org/ns/ldp#PreferMembership\"", "accept" => "application/n-triples, */*;q=0.5" })
  end

  def retrieve_root_node
    response = @http.get(ActiveFedora.fedora.base_uri, stream: true)
    response.each_line do |line|
      next unless /ldp#contains> <(?<uri>.*)> \.$/ =~ line
      items.insert(uri: uri, state: "identified", state_changed_at: DateTime.now) unless items.where(uri: uri, state: "identified").any?
      # Enqueue background job to do next pass on uri?
    end

    puts "#{DateTime.now} Found #{items.where(state: 'identified').count} nodes as children of root node." if options[:verbose]
  end

  def set_state(uri, updated_at)
    if !options[:force] && items.where(uri: uri, state: "processed").any? { |item| item[:updated_at] >= updated_at }
      "processed"
    else
      "waiting reindex"
    end
  end

  def tree_walk(uri)
    updated_at = nil
    model = nil
    children = []
    response = @http.get(uri, stream: true)
    response.each_line do |line|
      if /repository#lastModified> "(?<last_modified>.*)"/ =~ line
        updated_at = DateTime.parse(last_modified)
      elsif /model#hasModel> "(?<has_model>.*)"/ =~ line
        model = has_model
      elsif /ldp#contains> <(?<child_uri>.*)> \.$/ =~ line
        children << child_uri
      end
    end
    if model.nil?
      # Remove from list if not an AF::Base object
      items.where(uri: uri).delete
    else
      children.each { |child_uri| items.insert(uri: child_uri, state: "identified", state_changed_at: DateTime.now) unless items.where(uri: child_uri, state: "identified").any? }

      state = set_state(uri, updated_at)
      items.where(uri: uri, state: "identified").update(updated_at: updated_at, model: model, state: state, state_changed_at: DateTime.now)
    end
  end

  # OCFL methods
  # Walks an OCFL root looking for .nt files containing hasModel triples like:
  #
  #   <info:fedora/avr/50/ff/c3/30/50ffc330-64fe-4dd2-a534-72112ede437d> <info:fedora/fedora-system:def/model#hasModel> "Hydra::AccessControl" .
  #
  # The tree is walked lazily (Find.find) by a single producer thread that feeds paths into a
  # Queue, so processing starts on the first .nt file found instead of blocking on a Dir.glob
  # of the whole tree up front -- with 150k+ files under the root that upfront glob is itself
  # a slow, memory-heavy stat storm. Worker threads consume the queue via Parallel.each; since
  # each thread's work is dominated by DB I/O (batch inserts) rather than CPU, Ruby threads
  # parallelize this fine despite the GIL.
  def read_from_ocfl
    require 'find'
    require 'parallel'
    require 'time'

    # Producer: walks the tree depth-first and pushes matching paths as it finds them, rather
    # than collecting the whole 150k+-entry tree into an array before any work can start.
    paths = Queue.new
    producer = Thread.new do
      Find.find(options[:ocfl_root]) do |path|
        paths << path if path.end_with?('.nt') && File.file?(path)
      end
      paths << Parallel::Stop
    end
    producer.abort_on_exception = true

    # Consumers: Parallel recognizes a Queue (responds to #num_waiting/#pop) as a producer source
    # and pulls from it with a blocking pop, so workers start as soon as the first path arrives.
    Parallel.each(paths, in_threads: options[:parallel_threads] || 10) do |path|
      batch = []
      count = 0

      each_hasmodel_match(path) do |row|
        batch << row
        if batch.size >= (options[:batch_size] || 50)
          items.multi_insert(batch)
          count += batch.size
          batch.clear
        end
      end

      unless batch.empty?
        items.multi_insert(batch)
        count += batch.size
      end
    end

    producer.join
  end

  # Yields a { uri:, model:, updated_at:, state:, state_changed_at: } hash for each hasModel
  # triple found in path. Pre-filtering with String#include? (a fast C substring search) before
  # running the regex keeps this close to ripgrep's speed without shelling out.
  def each_hasmodel_match(path)
    has_model_line = /\A<info:fedora(\/[^>]*)>.*"([^"]*)"/
    timestamp = Time.now.utc
    File.foreach(path, encoding: 'BINARY') do |line|
      next unless line.include?('hasModel')
      next unless (match = has_model_line.match(line))

      yield(
        # The ocfl contains the uri base path, so we only need to prepend the host address
        uri: "#{ActiveFedora.fedora.host}#{match[1]}",
        model: match[2],
        updated_at: timestamp,
        state: "waiting reindex",
        state_changed_at: timestamp
      )
    end
  end

  # Solr Methods
  def read_from_solr
    # Skip supplemental files because they are not stored in Fedora
    # Skip indexed files and structural metadata because they are not Fedora::Base objects
    # Paginate this to avoid having one really large request?
    query = "has_model_ssim:[* TO *] AND -has_model_ssim:(SupplementalFile OR IndexedFile OR StructuralMetadata)"
    if options[:delta]
      last_updated_at = items.order(:updated_at).last[:updated_at]
      query += " AND timestamp:[#{(last_updated_at - 1.day).utc.iso8601} TO *]"
    end
    docs = options[:read_solr].conn.get("select", params: { q: query, qt: 'standard', fl: ["id", "timestamp", "has_model_ssim"], rows: 1_000_000_000 })["response"]["docs"]

    docs = process_documents(docs)

    items.import([:uri, :updated_at, :model, :state, :state_changed_at], docs.map(&:values).product([["waiting reindex", DateTime.now]]).map(&:flatten), commit_every: 10_000)

    calculate_delta_deletion if options[:delta]
  end

  def calculate_delta_deletion
    already_deleted_uris = items.where(state: ["waiting deletion", "deleted"]).order(:uri).distinct(:uri).select(:uri).pluck(:uri)
    already_indexed_uris = items.order(:uri).distinct(:uri).select(:uri).pluck(:uri)
    ids = options[:read_solr].conn.get("select", params: { q: "has_model_ssim:[* TO *]", qt: 'standard', fl: ["id"], sort: "id asc", rows: 1_000_000_000 })["response"]["docs"].pluck("id")
    uris = ids.collect { |id| ActiveFedora::Base.id_to_uri(id) }
    uris_to_delete = already_indexed_uris - already_deleted_uris - uris
    items.import([:uri, :state, :state_changed_at], uris_to_delete.product([["waiting deletion", DateTime.now]]).map(&:flatten), commit_every: 10_000)
  end

  def process_documents(docs)
    docs.map do |doc|
      standardize_document(doc)
    end

    docs.reject! do |doc|
      # Skip those that are already waiting reindex
      items.where(uri: doc["id"], state: "waiting reindex").any? ||
        # Skip those which haven't changed
        items.where(uri: doc["id"]).where(Sequel.lit('updated_at >= ?', doc["timestamp"])).any?
    end

    docs
  end

  def standardize_document(doc)
    # Need to transform ids into uris to match what we get from crawling fedora
    doc["id"] = ActiveFedora::Base.id_to_uri(doc["id"])
    # Need to transform timestamps into DateTime objects
    doc["timestamp"] = DateTime.parse(doc["timestamp"])
    model = doc["has_model_ssim"]&.first
    doc["model"] = model if model
    doc.delete("has_model_ssim")
  end
end

class Reindex
  attr_reader :items, :options, :reindex_limit, :batch_size, :softCommit, :uris_to_skip, :solr

  def initialize(items, options)
    @items = items
    @options = options
    @reindex_limit = options[:reindex_limit] || nil
    @batch_size = options[:batch_size] || 50
    @softCommit = true
    @uris_to_skip = [/\/poster$/, /\/thumbnail$/, /\/waveform$/, /\/captions$/, /\/structuralMetadata$/]
    @solr = options[:solr]
  end

  def execute
    model_prioritization.each do |model|
      items_for_reindexing_relation = items.where(state: "waiting reindex", model: model).limit(reindex_limit).map(:uri)

      if reindex_limit
        puts "#{DateTime.now} Attempting reindex of #{reindex_limit} #{model} nodes out of #{items.where(state: 'waiting reindex', model: model).count}." if options[:verbose]
        @reindex_limit -= items_for_reindexing_relation.count
      elsif options[:verbose]
        puts "#{DateTime.now} Attempting reindex of #{items.where(state: 'waiting reindex', model: model).count} #{model} nodes."
      end

      if options[:parallel_indexing]
        parallel_index(items_for_reindexing_relation)
      else
        single_thread_index(items_for_reindexing_relation)
      end
    end

    if options[:delta]
      begin
        puts "#{DateTime.now} Attempting deletion of #{items.where(state: 'waiting deletion').count} nodes." if options[:verbose]
        ids = items.where(state: "waiting deletion").map(:uri).collect { |uri| ActiveFedora::Base.uri_to_id(uri) }
        if ids.present?
          solr.conn.delete_by_id(ids)
          solr.conn.commit
          items.where(state: "waiting deletion").update(state: "deleted", state_changed_at: DateTime.now)
        end
      rescue Exception => e
        puts "#{DateTime.now} Error adding #{uri} to batch: #{e.message}"
        puts e.backtrace if options[:verbose]
        items.where(state: "waiting deletion").update(state: "errored", state_changed_at: DateTime.now)
      end
    end

    # Do a final hard commit and optimize
    solr.conn.commit
    solr.conn.optimize
  end

  private

  def add_to_batch(obj, uri, batch, batch_uris)
    batch << (obj.is_a?(MediaObject) ? obj.to_solr(include_child_fields: true) : obj.to_solr)
    batch_uris << uri
  end

  def handle_batch_error(uri, error, batch, batch_uris)
    puts "#{DateTime.now} Error adding #{uri} to batch: #{error.message}"
    puts error.backtrace if options[:verbose]
    batch_uris.delete(uri)
    batch.compact!
    batch.delete_if { |doc| ActiveFedora::Base.uri_to_id(uri) == doc[:id] }
    # Need to worry about removing masterfile attached files from the batch as well?
    items.where(uri: uri, state: "waiting reindex").update(state: "errored", state_changed_at: DateTime.now)
  end

  def model_prioritization
    models_for_all = items.map(:model).uniq - ["Hydra::AccessControl", "Hydra::AccessControls::Permission", "Admin::Unit", "Admin::Collection"]
    options[:only_models] || ["Hydra::AccessControl", "Hydra::AccessControls::Permission", "Admin::Unit", "Admin::Collection", models_for_all]
  end

  def parallel_index(items_for_reindexing)
    require 'parallel'
    require 'ruby-progressbar'

    Parallel.each(items_for_reindexing.each_slice(batch_size), in_threads: options[:parallel_threads] || 10, progress: "Reindexing") do |uris|
      batch = []
      batch_uris = []

      uris.each do |uri|
        if uris_to_skip.any? { |pattern| uri =~ pattern }
          items.where(uri: uri, state: "waiting reindex").update(state: "skipped", state_changed_at: DateTime.now)
          next
        end
        obj = ActiveFedora::Base.find(ActiveFedora::Base.uri_to_id(uri))
        add_to_batch(obj, uri, batch, batch_uris)
        # Handle speedy_af indexing
        speedy_af_indexing(obj, batch)
      rescue Exception => e
        handle_batch_error(uri, e, batch, batch_uris)
        next
      end

      begin
        process_batch(batch, batch_uris)
      rescue Exception => e
        puts "#{DateTime.now} Error persisting batch to solr: #{e.message}"
        puts e.backtrace if options[:verbose]
        items.where(uri: @batch_uris, state: "waiting reindex").update(state: "errored", state_changed_at: DateTime.now)
      end
    end
  end

  def process_batch(batch, batch_uris)
    solr.conn.add(batch, params: { softCommit: softCommit }) unless options[:dry_run]
    items.where(uri: batch_uris, state: "waiting reindex").update(state: "processed", state_changed_at: DateTime.now)
  end

  def single_thread_index(items_for_reindexing)
    batch = []
    batch_uris = []

    items_for_reindexing.each do |uri|
      begin
        obj = ActiveFedora::Base.find(ActiveFedora::Base.uri_to_id(uri))
        add_to_batch(obj, uri, batch, batch_uris)
        # Handle speedy_af indexing
        speedy_af_indexing(obj, batch)
      rescue Exception => e
        handle_batch_error(uri, e, batch, batch_uris)
        next
      end

      if (batch.count % batch_size).zero?
        process_batch(batch, batch_uris)
        batch.clear
        batch_uris.clear
        puts "#{DateTime.now} #{items.where(state: 'processed').count} processed" if options[:verbose]
      end
    end

    return if batch.blank?

    process_batch(batch, batch_uris)
    batch.clear
    batch_uris.clear
  end

  def speedy_af_indexing(obj, batch)
    return unless obj.is_a?(MasterFile) || obj.is_a?(Admin::Collection) || obj.is_a?(Admin::Unit)

    obj.declared_attached_files.each_pair do |_name, file|
      next if file.blank?
      file_doc = file.to_solr({}, external_index: true) if file.respond_to?(:update_external_index)
      file_doc[:uri_ss] = file_doc[:uri_ss].sub(ActiveFedora.fedora_config.credentials[:url], options[:file_fedora_url]) if options[:file_fedora_url].present? && file.is_a?(IndexedFile)
      batch << file_doc
    end
  end
end

# Environment Setup
puts "#{DateTime.now} Starting..." if options[:verbose]

solr_url = options[:solr_url]
solr_url ||= ENV['SOLR_URL']
solr = if options[:solr_auth]
         solr_user, solr_pass = options[:solr_auth]
         ActiveFedora::SolrService.new(url: solr_url, basic_auth: { user: solr_user, password: solr_pass })
       else
         ActiveFedora::SolrService.new(url: solr_url)
       end

read_solr_url = options[:read_solr_url]
read_solr = if read_solr_url.present? && options[:read_solr_auth].present?
              read_solr_user, read_solr_pass = options[:read_solr_auth]
              ActiveFedora::SolrService.new(url: read_solr_url, basic_auth: { user: read_solr_user, password: read_solr_pass })
            elsif read_solr_url.present?
              ActiveFedora::SolrService.new(url: read_solr_url)
            end

if options[:dry_run]
  DB = Sequel.sqlite # memory database, requires sqlite3
else
  database_url = options[:database_url]
  database_url ||= ENV['DATABASE_URL']
  DB = Sequel.connect(database_url, max_connections: 20, pool_timeout: 10)
end

if options[:prune]
  DB.drop_table(:reindexing_nodes)
  exit
end

unless DB.tables.include? :reindexing_nodes
  DB.create_table :reindexing_nodes do
    primary_key :id
    String :uri
    String :model
    DateTime :updated_at
    String :state
    DateTime :state_changed_at
    index :uri
    index :state
    index :state_changed_at
    index [:uri, :state]
  end
end
items = DB[:reindexing_nodes]

# Execution
Identification.new(items, options.merge(read_solr: read_solr)).execute unless options[:skip_identification]

Reindex.new(items, options.merge(solr: solr)).execute unless options[:skip_reindexing]

puts "#{DateTime.now} Completed" if options[:verbose]
