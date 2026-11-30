require 'json'
require 'net/http'
require_relative 'datasets'
require_relative 'http_client'
require_relative 'snapshot'

# The FGDC record USGS publishes for each dataset as a whole, which its collection record links, and an elevation
# model's index map as well. For the elevation models it's also where a viewer drawing an index map's tiles as one
# mosaic reads what their values measure, which neither a tile's GeoTIFF nor the index map says: its vertical datum
# and units.
#
# USGS keeps it as a file on the dataset's ScienceBase collection item (see Dataset#sciencebase_item), and
# ScienceBase serves a file by a hash of its contents rather than by its name, so the link changes whenever USGS
# revises the file. It's looked up from the item on each run rather than written down here.
class CollectionFgdc
  ITEM_URL = 'https://www.sciencebase.gov/catalog/item'
  FGDC_TYPE = 'application/fgdc+xml'
  FILE = 'collection-fgdc.jsonl'

  class Error < StandardError; end

  # Each dataset's collection item, by its slug, for the datasets that have one
  def self.items(datasets = Datasets::ALL)
    datasets.to_h { |dataset| [dataset.slug, dataset.sciencebase_item] }.compact
  end

  # An item that has no FGDC file gets no link: a record is complete without one. An item that can't be read keeps
  # the link its dataset's records already have, rather than stopping the run or taking the link away for a bad
  # day: the link only changes when USGS revises the file. Since 2026-11-25 ScienceBase, which is behind
  # Cloudflare, has refused GitHub's runners. Once ScienceBase can't be reached at all, after the client's
  # retries, the remaining items aren't asked either, since each would take as long again.
  # @param published [Hash{String => String}] each dataset's FGDC as its records link it now, by its slug
  def self.fetch(items = self.items, http: HttpClient.new, log: $stdout, published: {})
    kept = []
    unreachable = false
    urls = items.to_h do |slug, item|
      next [slug, fgdc_url(http, item)] unless unreachable

      kept << slug
      [slug, published[slug]]
    rescue Error, HttpClient::Error => e
      log.puts "ScienceBase: #{e.message}"
      unreachable = e.is_a?(HttpClient::Error)
      kept << slug
      [slug, published[slug]]
    end.compact
    log.puts "ScienceBase: FGDC records for #{urls.size} of the #{items.size} datasets with a collection item"
    warn_kept(kept, log) if kept.any?
    new(urls)
  end

  # Printed as a GitHub Actions annotation when run there, so that a run that succeeds still shows it
  def self.warn_kept(kept, log)
    message = "ScienceBase: #{kept.size} of the collection items couldn't be read, so #{kept.join(', ')} keep " \
              'the FGDC links their records already have'
    log.puts(ENV['GITHUB_ACTIONS'] == 'true' ? "::warning::#{message}" : message)
  end

  def self.fgdc_url(http, item)
    url = "#{ITEM_URL}/#{item}?format=json"
    response = http.get(url)
    raise Error, "#{url} answered #{response.code}#{refusal(response)}" unless response.is_a?(Net::HTTPSuccess)

    files = parse(url, response.body).fetch('files', [])
    files.find { |file| file['contentType'] == FGDC_TYPE }&.fetch('url', nil)
  end

  def self.parse(url, body)
    JSON.parse(body)
  rescue JSON::ParserError
    raise Error, "#{url} answered with something other than JSON: #{body.to_s[0, 80].inspect}"
  end

  # Whatever the response says about who refused: Cloudflare marks a challenge with cf-mitigated and answers
  # some blocks with a short "error code: 1010" body, while ScienceBase's own errors are HTML pages
  def self.refusal(response)
    details = %w[server cf-mitigated cf-ray].filter_map { |name| (value = response[name]) && "#{name}: #{value}" }
    body = response.body.to_s.strip
    details << body if body.length.between?(1, 200) && !body.start_with?('<')
    details.empty? ? '' : " (#{details.join('; ')})"
  end

  def self.load(dir)
    new(Snapshot.read(dir, FILE).to_h { |slug, url| [slug, url] })
  end

  # @param urls [Hash{String => String}] each dataset's FGDC, by its slug
  def initialize(urls)
    @urls = urls
  end

  # @return [String, nil] the dataset's FGDC, if USGS publishes one
  def url(slug)
    @urls[slug]
  end

  def save(dir)
    Snapshot.write(dir, FILE, @urls.sort.map { |slug, url| [slug, url] })
  end
end
