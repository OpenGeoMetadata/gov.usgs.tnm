require 'minitest/autorun'
require 'json'
require 'stringio'
require 'tmpdir'
require_relative '../collection_fgdc'
require_relative '../index_map'

class CollectionFgdcTest < Minitest::Test
  # Answers like ScienceBase's item API, from each item's files
  class FakeScienceBase
    Response = Struct.new(:code, :body, :headers) do
      def is_a?(type)
        type == Net::HTTPSuccess ? code == '200' : super
      end

      # Like Net::HTTPResponse's, a header by its name
      def [](name)
        headers.to_h[name]
      end
    end

    attr_reader :requests

    # @param items [Hash{String => Array, Integer, Response, :unreachable}] each item's files, the status it
    #   answers with, its whole response, or :unreachable for an HttpClient that gave up retrying
    def initialize(items)
      @items = items
      @requests = []
    end

    def get(url)
      @requests << url
      item = url[%r{/catalog/item/(\w+)\?format=json\z}, 1]
      case (files = @items.fetch(item, 404))
      when :unreachable then raise HttpClient::Error, "GET #{url} failed 5 times; last: Net::ReadTimeout"
      when Integer then Response.new(files.to_s, '')
      when Response then files
      else Response.new('200', JSON.generate('id' => item, 'files' => files))
      end
    end
  end

  FGDC = 'https://www.sciencebase.gov/catalog/file/get/4f70aa9fe4b058caae3f8de5?f=__disk__e4%2F8a%2F44'
  PUBLISHED = 'https://www.sciencebase.gov/catalog/file/get/4f70aa9fe4b058caae3f8de5?f=__disk__00%2F11%2F22'

  def fetch(items, sciencebase, log: StringIO.new, published: {})
    CollectionFgdc.fetch(items, http: sciencebase, log: log, published: published)
  end

  def test_takes_the_fgdc_file_from_each_models_collection_item
    sciencebase = FakeScienceBase.new(
      'item13' => [{ 'name' => 'preview.png', 'contentType' => 'image/png', 'url' => 'https://example.com/preview.png' },
                   { 'name' => 'USGS_3DEP_13_Collection.xml', 'contentType' => 'application/fgdc+xml', 'url' => FGDC }]
    )

    fgdc = fetch({ 'dem13' => 'item13' }, sciencebase)

    assert_equal FGDC, fgdc.url('dem13')
    assert_equal ['https://www.sciencebase.gov/catalog/item/item13?format=json'], sciencebase.requests
  end

  # A record is complete without it, so the run goes on: Small-scale Datasets' item holds none
  def test_a_dataset_whose_item_holds_no_fgdc_gets_no_link
    fgdc = fetch({ 'dem13' => 'item13' }, FakeScienceBase.new('item13' => []))

    assert_nil fgdc.url('dem13')
  end

  # ...but a ScienceBase that can't be read is not the same as an FGDC that isn't there, and a link taken away
  # for one bad day would come back the next. The FGDC records are only links, so the run goes on.
  def test_an_item_that_cannot_be_read_keeps_the_link_its_records_have
    fgdc = fetch({ 'dem13' => 'item13' }, FakeScienceBase.new('item13' => 403), published: { 'dem13' => PUBLISHED })

    assert_equal PUBLISHED, fgdc.url('dem13')
  end

  def test_an_item_that_can_be_read_takes_its_current_link_over_the_one_its_records_have
    sciencebase = FakeScienceBase.new('item13' => [{ 'contentType' => 'application/fgdc+xml', 'url' => FGDC }])

    assert_equal FGDC, fetch({ 'dem13' => 'item13' }, sciencebase, published: { 'dem13' => PUBLISHED }).url('dem13')
  end

  # A new dataset, whose records don't link one yet, gets its link once ScienceBase answers
  def test_an_item_that_cannot_be_read_and_whose_records_link_none_gets_no_link
    assert_nil fetch({ 'dem13' => 'item13' }, FakeScienceBase.new('item13' => 403)).url('dem13')
  end

  def test_only_the_items_that_cannot_be_read_keep_their_links
    sciencebase = FakeScienceBase.new('item13' => 500, 'item1' => [{ 'contentType' => 'application/fgdc+xml', 'url' => FGDC }])

    fgdc = fetch({ 'dem13' => 'item13', 'dem1' => 'item1' }, sciencebase, published: { 'dem13' => PUBLISHED, 'dem1' => PUBLISHED })

    assert_equal [PUBLISHED, FGDC], [fgdc.url('dem13'), fgdc.url('dem1')]
  end

  # Each would take as long again as the client's retries
  def test_stops_asking_once_sciencebase_cannot_be_reached
    sciencebase = FakeScienceBase.new('item13' => :unreachable, 'item1' => [])

    fgdc = fetch({ 'dem13' => 'item13', 'dem1' => 'item1' }, sciencebase, published: { 'dem13' => PUBLISHED, 'dem1' => PUBLISHED })

    assert_equal ['https://www.sciencebase.gov/catalog/item/item13?format=json'], sciencebase.requests
    assert_equal [PUBLISHED, PUBLISHED], [fgdc.url('dem13'), fgdc.url('dem1')]
  end

  # A Cloudflare challenge page, say, which answers 200
  def test_an_item_that_answers_with_something_other_than_json_keeps_its_link
    sciencebase = FakeScienceBase.new('item13' => FakeScienceBase::Response.new('200', '<!DOCTYPE html><html>'))

    assert_equal PUBLISHED, fetch({ 'dem13' => 'item13' }, sciencebase, published: { 'dem13' => PUBLISHED }).url('dem13')
  end

  # So the log tells Cloudflare refusing the client from ScienceBase refusing the request
  def test_logs_what_a_refusal_says_about_who_refused
    log = StringIO.new
    refusal = FakeScienceBase::Response.new('403', 'error code: 1010', { 'server' => 'cloudflare', 'cf-ray' => 'a62bfd31a926752e-IAD' })

    fetch({ 'dem13' => 'item13' }, FakeScienceBase.new('item13' => refusal), log: log)

    assert_includes log.string, 'https://www.sciencebase.gov/catalog/item/item13?format=json answered 403 ' \
                                '(server: cloudflare; cf-ray: a62bfd31a926752e-IAD; error code: 1010)'
  end

  def test_leaves_an_html_error_page_out_of_the_log
    log = StringIO.new
    refusal = FakeScienceBase::Response.new('500', '<html><body>Internal Server Error</body></html>', { 'server' => 'cloudflare' })

    fetch({ 'dem13' => 'item13' }, FakeScienceBase.new('item13' => refusal), log: log)

    assert_includes log.string, 'answered 500 (server: cloudflare)'
  end

  def test_warns_which_datasets_kept_their_links
    log = StringIO.new

    fetch({ 'dem13' => 'item13', 'dem1' => 'item1' }, FakeScienceBase.new('item13' => 403, 'item1' => []), log: log)

    assert_includes log.string, "ScienceBase: 1 of the collection items couldn't be read, so dem13 keep"
  end

  # Where a run that succeeds still shows it
  def test_warns_as_a_github_actions_annotation_there
    log = StringIO.new
    actions = ENV.fetch('GITHUB_ACTIONS', nil)
    ENV['GITHUB_ACTIONS'] = 'true'

    fetch({ 'dem13' => 'item13' }, FakeScienceBase.new('item13' => 403), log: log)

    assert_match(/^::warning::ScienceBase: 1 of the collection items couldn't be read/, log.string)
  ensure
    ENV['GITHUB_ACTIONS'] = actions
  end

  def test_says_nothing_of_kept_links_when_every_item_was_read
    log = StringIO.new

    fetch({ 'dem13' => 'item13' }, FakeScienceBase.new('item13' => []), log: log)

    refute_includes log.string, "couldn't be read"
  end

  # Its landing page, for most datasets
  def test_takes_a_datasets_collection_item_from_its_landing_page
    assert_equal '4f70b219e4b058caae3f8e19', CollectionFgdc.items.fetch('nbd')
  end

  # A dataset whose landing page is a USGS program page has its item named: Contours' is 3DEP's
  def test_takes_a_named_collection_item_for_a_dataset_whose_landing_page_is_elsewhere
    assert_equal '4f70ab22e4b058caae3f8deb', CollectionFgdc.items.fetch('contours')
  end

  def test_knows_the_collection_item_of_every_dataset
    Datasets::ALL.each { |dataset| assert CollectionFgdc.items.key?(dataset.slug), "no collection item for #{dataset.slug}" }
  end

  def test_looks_up_nothing_for_a_dataset_with_no_known_item
    elsewhere = Datasets.fetch('contours').with(slug: 'elsewhere')

    assert_empty CollectionFgdc.items([elsewhere])
  end

  def test_keeps_what_it_found_in_the_snapshot
    Dir.mktmpdir do |dir|
      fetch({ 'dem13' => 'item13' }, FakeScienceBase.new('item13' => [{ 'contentType' => 'application/fgdc+xml', 'url' => FGDC }])).save(dir)

      assert_equal FGDC, CollectionFgdc.load(dir).url('dem13')
    end
  end
end
