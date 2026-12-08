namespace :discovery do
  # Preview:  bin/rails discovery:backfill_browse_city
  # Apply:    APPLY=1 bin/rails discovery:backfill_browse_city
  # Safe to repeat; prints every group it would change (or changed).
  desc "Bring groups.browse_city in line with groups.city (preview unless APPLY=1)"
  task backfill_browse_city: :environment do
    apply = ENV["APPLY"] == "1"
    changes = DiscoveryCity.backfill_browse_city!(apply: apply)
    changes.each do |id, name, city, from, to|
      puts [id, name, city.inspect, "#{from.inspect} -> #{to.inspect}"].join("\t")
    end
    puts "#{changes.size} group(s) #{apply ? 'updated' : 'would change (preview; APPLY=1 to write)'}"
  end
end
