# frozen_string_literal: true

# Explain why races do or don't count toward a calculation like a BAR. Prints a plain-text report to copy and paste.
#
# Runs the calculation in memory. Doesn't save anything. Doesn't include people's names.
#
# From Rails console:
#   Calculations::V3::Diagnostic.print                                            # list calculations
#   Calculations::V3::Diagnostic.print("road_bar")                                      # races with no counted results
#   Calculations::V3::Diagnostic.print("road_bar", year: 2025, event: "Banana Belt") # all races in matching events
#
# The first argument can be a calculation's key, name, or ID. event can be part of an event's name or an ID.
class Calculations::V3::Diagnostic
  COUNTED = "counted"

  EXPLANATIONS = {
    "below_minimum_events" => "participant has too few events",
    "calculated" => "event is not a SingleDayEvent, so it's treated as a calculated overall. " \
                    "Counts only if it's added to the calculation's events",
    "category_worst_result" => "bottom 10% of category",
    "different_discipline" => "race/event discipline is not one of the calculation's disciplines",
    "dnf" => "DNF",
    "event_type" => "event type is not included in calculations",
    "members_only" => "membership doesn't cover December 31 of the calculation year",
    "multiplier_zero" => "event is in the calculation's events with a multiplier of 0",
    "no_participant" => "result has no person (or no team, for team calculations)",
    "no_place" => "result has no numeric place (blank, DQ, DNS, etc.)",
    "no_points" => "source result has no points",
    "not_calculation_category" => "race category doesn't match any of the calculation's categories",
    "not_source_event" => "event is not one of the calculation's source events",
    "place_out_of_points" => "placed below the last scoring place",
    "rejected_category" => "category is explicitly rejected by the calculation",
    "results_per_event" => "participant has better results in the same event",
    "sanctioned_by" => "event is sanctioned by a different association",
    "worse_result" => "participant is over the maximum number of events",
    "wrong_year" => "result's year column is different than the calculation's year"
  }.freeze

  def self.print(key = nil, year: Time.zone.today.year, event: nil, io: $stdout)
    calculations = Calculations::V3::Calculation.where(year: year)
    calculation = find_calculation(calculations, key) if key

    if calculation
      io.puts new(calculation, event: event).to_s
    else
      io.puts "No calculation '#{key}' in #{year}" if key
      io.puts "Calculations in #{year}:"
      calculations.order(:name).each { |c| io.puts "  #{c.key || c.id}: #{c.name}" }
    end

    nil
  end

  def self.find_calculation(calculations, key)
    return Calculations::V3::Calculation.find_by(id: key) if key.to_s.match?(/\A\d+\z/)

    calculations.find_by(key: key) || calculations.find_by(name: key)
  end

  attr_reader :calculation, :event_query

  def initialize(calculation, event: nil)
    # Fresh copy because calculations cache source events and rules
    @calculation = Calculations::V3::Calculation.find(calculation.id)
    @event_query = event.presence
  end

  def to_s
    lines = header
    begin
      outcomes = calculate_outcomes
      rows = races.map { |race| row(race, outcomes) }
      lines += summary(rows) + details(rows) + legend(rows)
    rescue StandardError => e
      # calculate! would likely raise the same error and leave old results in place
      lines += ["", "CALCULATION RAISED #{e.class}: #{e.message}", *e.backtrace.first(5)]
    end
    lines.join("\n")
  end

  private

  Outcome = Struct.new(:reason, :category)
  Row = Struct.new(:race, :reasons, :categories, :published, :notes) do
    def results_count
      reasons.values.sum
    end

    def counted
      reasons.fetch(COUNTED, 0)
    end

    def main_reason
      return "no_results" if reasons.empty?

      reasons.max_by(&:last).first
    end
  end

  # Same steps as Calculation#calculate!, but don't create the event, update dates, or save results
  def calculate_outcomes
    source_results = calculation.source_results.to_a
    @models = calculation.results_to_models(source_results)
    calculator = Calculations::V3::Calculator.new(
      calculations_events: calculation.model_calculations_events,
      logger: Rails.logger,
      rules: calculation.rules,
      source_events: calculation.model_source_events,
      source_results: @models,
      year: calculation.year
    )

    parents = {}
    calculator.calculate!.each do |event_category|
      event_category.results.each do |result|
        result.source_results.each { |source_result| parents[source_result.id] = [event_category, result] }
      end
    end

    @models.to_h { |model| [model.id, outcome(model, *parents[model.id])] }
  end

  def outcome(model, event_category = nil, result = nil)
    Outcome.new(outcome_reason(model, event_category, result).to_s, event_category&.name)
  end

  def outcome_reason(model, event_category, result)
    return removed_reason(model) if result.nil?

    rejected = [model, result, event_category].detect(&:rejected?)
    return rejected.rejection_reason if rejected
    return COUNTED if model.points.positive?

    zero_points_reason(model)
  end

  # Some steps remove results without recording a reason
  def removed_reason(model)
    return "different_discipline" if disciplines.any? && !model.discipline&.name.in?(disciplines)
    return "no_participant" if model.participant.id.nil?

    model.rejection_reason || "no_points"
  end

  def zero_points_reason(model)
    return "multiplier_zero" if model.event.zero_points?
    return "no_place" unless model.placed?

    calculation.points_for_place ? "place_out_of_points" : "no_points"
  end

  # Not in the calculation's SQL query
  def unselected_reason(race, result_year)
    return "wrong_year" if result_year != calculation.year
    return "event_type" unless race.event.type.nil? || race.event.type.in?(::Event::TYPES)

    "not_source_event"
  end

  def races
    @races ||= ::Race.where(event_id: candidate_events.map(&:id)).includes(:category, :discipline, :event).to_a
                     .select { |race| event_query || in_discipline?(race) }
                     .sort_by { |race| [race.event.date, race.event_id, race.name.to_s] }
  end

  def candidate_events
    events = ::Event.year(calculation.year)
    if event_query
      matches = events.where("events.name like ?", "%#{::Event.sanitize_sql_like(event_query.to_s)}%")
      matches = matches.or(events.where(id: event_query)) if event_query.to_s.match?(/\A\d+\z/)
      # Include all of a series' or stage race's events
      return matches.or(events.where(parent_id: matches.pluck(:id))).to_a
    end

    return calculation.source_events.to_a if calculation.source_event || calculation.source_event_keys.any? || calculation.specific_events?

    # Don't list other calculations' results
    calculated_ids = Calculations::V3::Calculation.where.not(event_id: nil).pluck(:event_id) - calculation.events.map(&:id)
    events.where(type: [nil, *::Event::TYPES]).where.not(id: calculated_ids).to_a
  end

  def in_discipline?(race)
    disciplines.empty? || race_discipline(race).in?(disciplines)
  end

  def race_discipline(race)
    race.discipline&.name || race.event.discipline
  end

  def disciplines
    @disciplines ||= calculation.disciplines.map(&:name)
  end

  def row(race, outcomes)
    results = results_by_race_id.fetch(race.id, [])
    reasons = Hash.new(0)
    categories = Hash.new(0)

    results.each do |id, result_year|
      outcome = outcomes[id]
      reasons[outcome ? outcome.reason : unselected_reason(race, result_year)] += 1
      categories[outcome.category] += 1 if outcome&.category
    end

    Row.new(race, reasons, categories, results.count { |id, _| id.in?(published_ids) }, notes(race, reasons))
  end

  def notes(race, reasons)
    notes = []
    if reasons.key?("not_calculation_category") && mapped?(race)
      notes << "HAS A CATEGORY MAPPING, but still rejected"
    end
    notes << "sanctioned by #{race.event.sanctioned_by.inspect}" if reasons.key?("sanctioned_by")
    multiplier = calculation.model_events[race.event_id].multiplier
    notes << "multiplier x#{multiplier}" if multiplier != 1
    notes << "field size #{calculation.field_size(race)}" if calculation.field_size(race) >= 75
    notes << "event type #{race.event.type.inspect}" if reasons.key?("calculated") || reasons.key?("event_type")
    notes
  end

  def mapped?(race)
    calculation.rules.category_rules.flat_map(&:mappings).any? do |mapping|
      mapping.category.name == race.name && mapping.discipline&.name == race_discipline(race)
    end
  end

  def results_by_race_id
    @results_by_race_id ||= ::Result.where(race_id: races.map(&:id)).pluck(:race_id, :id, :year)
                                    .group_by(&:first).transform_values { |rows| rows.map { |_, id, year| [id, year] } }
  end

  # Source results that have points in the calculation's saved results
  def published_ids
    @published_ids ||= ::ResultSource.joins(:calculated_result)
                                     .where(results: { event_id: calculation.event_id, rejected: false })
                                     .where(rejected: false).where("result_sources.points > 0")
                                     .pluck(:source_result_id).to_set
  end

  def header
    [
      "=== #{calculation.name} #{calculation.year} (key: #{calculation.key.inspect}, id: #{calculation.id}) ===",
      *dates,
      "rules: #{calculation.rules.to_h.except(:categories, :association).map { |key, value| "#{key}=#{value.inspect}" }.join(' ')}",
      "categories: #{calculation.rules.category_rules.map { |rule| category_rule(rule) }.join('; ')}",
      *calculation.calculations_events.map { |e| "event: #{e.event&.name} (##{e.event_id}) multiplier=#{e.multiplier}" }
    ]
  end

  def dates
    effective_year = RacingAssociation.current.effective_year
    last_result_at = ::Result.where(event_id: calculation.event_id).maximum(:updated_at) if calculation.event_id
    lines = [
      "now: #{Time.zone.now}  nightly calculation year: #{effective_year}",
      "last calculated: #{calculation.event&.updated_at || 'never'}  last change to calculated results: #{last_result_at || 'none'}"
    ]
    if effective_year != calculation.year
      lines << "WARNING: nightly calculation only calculates #{effective_year}, so #{calculation.year} is not being updated"
    end
    lines
  end

  def category_rule(rule)
    text = rule.name.dup
    text << " [REJECT]" if rule.reject?
    text << " [max events #{rule.maximum_events}]" if rule.maximum_events
    text << " <= #{rule.mappings.map { |m| "#{m.category.name} (#{m.discipline&.name || 'no discipline'})" }.join(', ')}" if rule.mappings.any?
    text
  end

  def summary(rows)
    totals = rows.each_with_object(Hash.new(0)) { |row, sums| row.reasons.each { |reason, count| sums[reason] += count } }
    stale = rows.count { |row| row.counted.positive? && row.published.zero? }
    [
      "",
      "races: #{rows.size}  with counted results: #{rows.count { |row| row.counted.positive? }}  " \
      "with none: #{rows.count { |row| row.counted.zero? }}  should count, but not in saved results: #{stale}",
      "results: #{tally(totals)}"
    ]
  end

  # Races that have no points, now or in the saved results. Or, all races if looking at specific events.
  def details(rows)
    rows = rows.reject { |row| group_name(row) == COUNTED } unless event_query
    return ["", "No races to show"] if rows.empty?

    rows.group_by { |row| group_name(row) }
        .sort_by { |_, group| -group.size }
        .flat_map { |name, group| ["", "--- #{name}: #{group.size} races ---", *group.map { |row| line(row) }] }
  end

  def group_name(row)
    return row.main_reason if row.counted.zero?

    row.published.zero? ? "should count, but not in saved results" : COUNTED
  end

  def line(row)
    event = row.race.event
    text = "#{event.date} #{event.full_name} (##{event.id}) | #{row.race.name} (race ##{row.race.id}) | #{race_discipline(row.race)} | " \
           "results=#{row.results_count} counted=#{row.counted} saved=#{row.published}"
    reasons = row.reasons.except(COUNTED)
    text << " | #{tally(reasons)}" if reasons.any?
    text << " | to: #{tally(row.categories)}" if row.categories.any?
    text << " | #{row.notes.join(', ')}" if row.notes.any?
    text
  end

  def legend(rows)
    reasons = rows.flat_map { |row| row.reasons.keys }.uniq.sort & EXPLANATIONS.keys
    return [] if reasons.empty?

    ["", "Reasons:", *reasons.map { |reason| "  #{reason}: #{EXPLANATIONS[reason]}" }]
  end

  def tally(counts)
    counts.sort_by { |_, count| -count }.map { |name, count| "#{name} #{count}" }.join(", ")
  end
end
