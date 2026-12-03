require 'launchdarkly-server-sdk'
require 'json'
require 'logger'
require 'net/http'
require 'sinatra'

require './client_entity'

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
      'wrapper',
      'service-endpoints',
      'tls:verify-peer',
      'flag-overrides',
      'postfork',
    ],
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

post '/clients/:id' do |clientId|
  client = clients[clientId]
  return 404 if client.nil?

  params = JSON.parse(request.body.read, :symbolize_names => true)

  client.log.info("Processing request for client #{clientId}")
  client.log.debug("Parameters: #{params}")

  case params[:command]
  when "evaluate"
    response = client.evaluate(params[:evaluate])
    return [200, nil, response.to_json]
  when "evaluateAll"
    response = {:state => client.evaluate_all(params[:evaluateAll])}
    return [200, nil, response.to_json]
  when "secureModeHash"
    response = {:result => client.secure_mode_hash(params[:secureModeHash])}
    return [200, nil, response.to_json]
  when "customEvent"
    client.track(params[:customEvent])
    return 201
  when "identifyEvent"
    client.identify(params[:identifyEvent])
    return 201
  when "flushEvents"
    client.flush_events
    return 201
  when "getBigSegmentStoreStatus"
    status = client.get_big_segment_store_status
    return [200, nil, status.to_json]
  when "migrationVariation"
    response = {:result => client.migration_variation(params[:migrationVariation]).to_s}
    return [200, nil, response.to_json]
  when "migrationOperation"
    response = {:result => client.migration_operation(params[:migrationOperation]).to_s}
    return [200, nil, response.to_json]
  when "contextComparison"
    response = {:equals => client.context_comparison(params[:contextComparison])}
    return [200, nil, response.to_json]
  when "registerFlagChangeListener"
    client.register_flag_change_listener(params[:registerFlagChangeListener])
    return 201
  when "registerFlagValueChangeListener"
    client.register_flag_value_change_listener(params[:registerFlagValueChangeListener])
    return 201
  when "postfork"
    client.postfork
    return 201
  when "unregisterListener"
    success = client.unregister_listener(params[:unregisterListener])
    return success ? 201 : [400, nil, {:error => "no listener with that id"}.to_json]
  end

  return [400, nil, {:error => "Unknown command requested"}.to_json]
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
