require 'launchdarkly-server-sdk'
require 'json'
require 'logger'
require 'net/http'
require 'sinatra'

require './client_entity'
require './forked_client'

configure :development do
  disable :show_exceptions
  set :host_authorization, { permitted_hosts: [] }
end

$log = Logger.new(STDOUT)
$log.formatter = proc {|severity, datetime, progname, msg|
  "[GLOBAL] #{datetime.strftime('%Y-%m-%d %H:%M:%S.%3N')} #{severity} #{progname} #{msg}\n"
}

set :bind, '0.0.0.0'
set :port, (ENV['PORT'] || 9000).to_i
set :logging, false

clients = {}
clientCounter = 0

get '/' do
  {
    capabilities: [
      'server-side',
      'server-side-polling',
      'big-segments',
      'all-flags-with-reasons',
      'all-flags-client-side-only',
      'all-flags-details-only-for-tracked-flags',
      'filtering',
      'filtering-strict',
      'secure-mode-hash',
      'tags',
      'migrations',
      'event-gzip',
      'optional-event-gzip',
      'diagnostic-events',
      'event-delivery-cooldown',
      'event-sampling',
      'context-comparison',
      'polling-gzip',
      'inline-context-all',
      'instance-id',
      'anonymous-redaction',
      'evaluation-hooks',
      'hook-environment-id',
      'omit-anonymous-contexts',
      'client-prereq-events',
      'persistent-data-store-consul',
      'persistent-data-store-dynamodb',
      'persistent-data-store-redis',
      'persistent-data-store-recovery',
      'flag-change-listeners',
      'flag-value-change-listeners',
      'fdv1-fallback',
      'retry-conformance-fdv1-streaming',
      'retry-conformance-fdv1-polling',
      'retry-conformance-fdv2',
      'wrapper',
      'service-endpoints',
      'tls:verify-peer',
      'flag-overrides',
    ] + postfork_capability,
  }.to_json
end

delete '/' do
  $log.info("Test service has told us to exit")
  Thread.new { sleep 1; exit }
  return 204
end

post '/' do
  opts = JSON.parse(request.body.read, :symbolize_names => true)
  tag = "[#{opts[:tag]}]"

  clientCounter += 1
  clientId = clientCounter.to_s

  log = Logger.new(STDOUT)
  log.formatter = proc {|severity, datetime, progname, msg|
    "#{tag} #{datetime.strftime('%Y-%m-%d %H:%M:%S.%3N')} #{severity} #{progname} #{msg}\n"
  }

  log.info("Starting client")
  log.debug("Parameters: #{opts}")

  client = ClientEntity.new(log, opts[:configuration])

  if !client.initialized? && opts[:configuration][:initCanFail] == false
    client.close()
    return [500, nil, "Failed to initialize"]
  end

  clientResourceUrl = "/clients/#{clientId}"
  clients[clientId] = client
  return [201, {'Location' => clientResourceUrl}, nil]
end

#
# Runs a command on a client entity.
#
# @return [Array] the status, the body or nil, and an entity that replaces this one or nil
#
def run_command(client, params)
  return client.forward(params) if client.is_a?(ForkedClient)

  case params[:command]
  when "evaluate"
    response = client.evaluate(params[:evaluate])
    [200, response.to_json]
  when "evaluateAll"
    response = {:state => client.evaluate_all(params[:evaluateAll])}
    [200, response.to_json]
  when "secureModeHash"
    response = {:result => client.secure_mode_hash(params[:secureModeHash])}
    [200, response.to_json]
  when "customEvent"
    client.track(params[:customEvent])
    [201, nil]
  when "identifyEvent"
    client.identify(params[:identifyEvent])
    [201, nil]
  when "flushEvents"
    client.flush_events
    [201, nil]
  when "getBigSegmentStoreStatus"
    status = client.get_big_segment_store_status
    [200, status.to_json]
  when "migrationVariation"
    response = {:result => client.migration_variation(params[:migrationVariation]).to_s}
    [200, response.to_json]
  when "migrationOperation"
    response = {:result => client.migration_operation(params[:migrationOperation]).to_s}
    [200, response.to_json]
  when "contextComparison"
    response = {:equals => client.context_comparison(params[:contextComparison])}
    [200, response.to_json]
  when "registerFlagChangeListener"
    client.register_flag_change_listener(params[:registerFlagChangeListener])
    [201, nil]
  when "registerFlagValueChangeListener"
    client.register_flag_value_change_listener(params[:registerFlagValueChangeListener])
    [201, nil]
  when "postfork"
    [201, nil, ForkedClient.new(client, method(:run_command))]
  when "unregisterListener"
    success = client.unregister_listener(params[:unregisterListener])
    success ? [201, nil] : [400, {:error => "no listener with that id"}.to_json]
  else
    [400, {:error => "Unknown command requested"}.to_json]
  end
end

#
# Postfork needs a real fork. JRuby and Windows do not support fork.
#
def postfork_capability
  Process.respond_to?(:fork) ? ['postfork'] : []
end

post '/clients/:id' do |clientId|
  client = clients[clientId]
  return 404 if client.nil?

  params = JSON.parse(request.body.read, :symbolize_names => true)

  client.log.info("Processing request for client #{clientId}")
  client.log.debug("Parameters: #{params}")

  status, body, replacement = run_command(client, params)
  clients[clientId] = replacement if replacement
  body.nil? ? status : [status, nil, body]
end

delete '/clients/:id' do |clientId|
  client = clients[clientId]
  return 404 if client.nil?
  clients.delete(clientId)
  client.close

  return 204
end

error do
  env['sinatra.error'].message
end
