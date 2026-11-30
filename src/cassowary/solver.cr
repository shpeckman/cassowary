# src/cassowary/solver.cr

# The markers of a constraint in the tableau.
private struct Cassowary::Tag
  getter marker : Sym
  getter other : Sym

  def initialize(@marker : Sym = Sym::INVALID, @other : Sym = Sym::INVALID)
  end
end

# The constraint behind an edit variable, its last suggested value, and for an edited
# expression the required constraint that ties the variable to it.
private struct Cassowary::EditInfo
  getter tag : Tag
  getter constraint : Constraint
  getter constant : Float64
  getter link : Constraint?

  def initialize(@tag : Tag, @constraint : Constraint, @constant : Float64, @link : Constraint? = nil)
  end

  def with_constant(constant : Float64) : EditInfo
    EditInfo.new(@tag, @constraint, constant, @link)
  end

  def with_link(link : Constraint) : EditInfo
    EditInfo.new(@tag, @constraint, @constant, link)
  end
end

# A variable known to the solver, its column and the number of constraints using it.
private struct Cassowary::VarInfo
  getter variable : Variable
  getter symbol : Sym
  getter count : Int32

  def initialize(@variable : Variable, @symbol : Sym, @count : Int32 = 0)
  end

  def with_count(count : Int32) : VarInfo
    VarInfo.new(@variable, @symbol, count)
  end
end

# An incremental solver for a system of linear constraints.
#
# Add and remove constraints at any time, steer edit variables with `#suggest`, and call
# `#update` to write the solution into the variables.
#
# ```
# x = Variable.new("x")
# solver = Solver.new
# solver.add(x >= 10)
# solver.add((x == 0).strength(:weak))
# solver.update
# x.value # => 10.0
# ```
class Cassowary::Solver
  # Relative size below which an objective coefficient counts as rounding residue.
  private RESIDUE = 1.0e-12

  # Relative tolerance for row constants: a constant counts as zero below this times the
  # largest magnitude the solver has been given.
  private CONSTANT_EPSILON = 1.0e-8

  # A pivot element smaller than this times the largest coefficient of its row is
  # rounding noise; dividing by it would blow the tableau up.
  private PIVOT_TOLERANCE = 1.0e-7

  # Rows kept for reuse by the rollback journal.
  private SPARE_ROWS = 256

  # Pivots one simplex run may take per symbol, plus a floor, before the solver assumes
  # rounding has made it cycle.
  private PIVOTS_PER_SYMBOL =  16
  private PIVOTS_FLOOR      = 256

  # Raised when rounding has corrupted the tableau; `#recovering` rebuilds it.
  private class Stall < Exception
  end

  @cns = Hash(Constraint, Tag).new
  # Largest constant magnitude added or suggested, at least 1; scales `negligible?`.
  @scale = 1.0
  @vars = Hash(UInt64, VarInfo).new
  @edits = Hash(UInt64, EditInfo).new

  # Indexed by symbol id; id 0 is `Sym::INVALID`.
  @symbols : Array(Sym) = [Sym::INVALID] of Sym
  @rows = [nil] of Row(Float64)?
  @columns = [nil] of SymSet?
  @markers = [nil] of Constraint?
  @free_ids = [] of UInt32

  @infeasible = [] of Sym
  @objective = Row(Cost).new(Cost::ZERO)
  @artificial : Row(Float64)? = nil
  @dirty = false

  # Rollback journal of a required constraint that may be rejected.
  @journaling = false
  @journal = [] of {Sym, Row(Float64)?}
  @journaled = [false]
  @created = [] of Sym
  @saved_objective = Row(Cost).new(Cost::ZERO)
  @spare_rows = [] of Row(Float64)

  # Adds *constraint* to the solver and returns it.
  #
  # Raises `DuplicateConstraint` if the constraint is already in the solver and
  # `UnsatisfiableConstraint` if it is required and conflicts with the required constraints.
  # A rejected constraint leaves the solver unchanged.
  def add(constraint : Constraint) : Constraint
    raise DuplicateConstraint.new(constraint) if @cns.has_key?(constraint)
    conflicts = recovering { insert(constraint) }
    raise UnsatisfiableConstraint.new(constraint, conflicts) if conflicts
    constraint
  end

  # Adds *constraint* to the tableau. Returns the required constraints it conflicts with,
  # or nil once it is added.
  private def insert(constraint : Constraint) : Array(Constraint)?
    grow_scale(constraint.scaled_constant)
    tag, row = create_row(constraint)
    subject = choose_subject(row, tag)
    conflicts = nil

    if subject.invalid? && row.all_symbols?(&.dummy?)
      if negligible?(row.constant)
        subject = tag.marker
      else
        conflicts = conflicts_in(row)
        recycle(row)
      end
    end

    unless conflicts
      if !subject.invalid?
        row.solve_for(subject)
        substitute(subject, row)
        put_row(subject, row)
      elsif tag.marker.slack?
        conflicts = add_infeasible_row(row, tag.marker)
      else
        conflicts = add_with_artificial_variable(row)
      end
    end

    if conflicts
      free_symbol(tag.marker)
      free_symbol(tag.other) unless tag.other.invalid?
      return conflicts
    end

    @cns[constraint] = tag
    @markers[tag.marker.id] = constraint
    @markers[tag.other.id] = constraint unless tag.other.invalid?
    each_variable(constraint) { |variable| retain(variable) }
    @dirty = true
    nil
  end

  # Adds every constraint of *constraints*, in order.
  #
  # Raises like `#add`; the constraints added before the failing one are removed again,
  # so a failure leaves the solver's constraints unchanged.
  def add(constraints : Enumerable(Constraint)) : Nil
    added = [] of Constraint
    begin
      constraints.each { |constraint| added << add(constraint) }
    rescue error : Error
      added.reverse_each { |constraint| remove(constraint) }
      raise error
    end
  end

  # :ditto:
  def add(first : Constraint, *rest : Constraint) : Nil
    add(rest.to_a.unshift(first))
  end

  # Removes *constraint* from the solver.
  #
  # Raises `UnknownConstraint` if the constraint is not in the solver.
  def remove(constraint : Constraint) : Nil
    tag = @cns.delete(constraint) || raise UnknownConstraint.new(constraint)

    remove_marker_effects(tag.marker, constraint.strength) if tag.marker.error?
    remove_marker_effects(tag.other, constraint.strength) if tag.other.error?
    unless remove_symbol(tag.marker)
      # The constraint is already out of `@cns`, so the rebuild completes the removal.
      rebuild
      return
    end
    free_symbol(tag.marker)
    drop_symbol(tag.other) unless tag.other.invalid?
    each_variable(constraint) { |variable| release(variable) }
    @dirty = true
    shrink_scale if constraint.scaled_constant.abs >= @scale
  end

  # Removes every constraint of *constraints*.
  #
  # Raises `UnknownConstraint` before removing anything if one of them is not in the
  # solver.
  def remove(constraints : Enumerable(Constraint)) : Nil
    unique = constraints.to_a.uniq
    unique.each { |constraint| raise UnknownConstraint.new(constraint) unless has?(constraint) }
    unique.each { |constraint| remove(constraint) }
  end

  # :ditto:
  def remove(first : Constraint, *rest : Constraint) : Nil
    remove(rest.to_a.unshift(first))
  end

  # Returns a minimal set of required constraints in the solver that *constraint*
  # conflicts with: together they reject it, and without any one of them they accept
  # it. Other required constraints may conflict with it as well.
  #
  # The set is empty when *constraint* can be added or contradicts itself on its own.
  # Leaves the solver unchanged. It costs one trial solve per constraint involved in the
  # conflict, so call it to diagnose a rejection: a few hundred constraints take well
  # under a second, a conflict through a thousand takes seconds.
  def explain(constraint : Constraint) : Array(Constraint)
    return [] of Constraint if @cns.has_key?(constraint) || !constraint.strength.required?

    required = @cns.keys.select(&.strength.required?)
    candidates = conflicts_with(required, constraint) || return [] of Constraint
    candidates = required unless conflicts_with(candidates, constraint)

    scratch = Solver.new
    scratch.add(candidates)
    candidates.select do |candidate|
      scratch.remove(candidate)
      begin
        scratch.add(constraint)
      rescue UnsatisfiableConstraint
        next false
      end
      scratch.remove(constraint)
      scratch.add(candidate)
      true
    end
  end

  # Returns whether *constraint* is in the solver.
  def has?(constraint : Constraint) : Bool
    @cns.has_key?(constraint)
  end

  # Returns the constraints added with `#add`, in the order they were added.
  def constraints : Array(Constraint)
    hidden = Set(Constraint).new
    @edits.each_value do |info|
      hidden << info.constraint
      info.link.try { |link| hidden << link }
    end
    @cns.keys.reject { |constraint| hidden.includes?(constraint) }
  end

  # Returns the value the solver assigns *variable*, without writing it into the
  # variable; zero for a variable no constraint uses.
  #
  # Unlike `#update`, this lets several solvers share a variable.
  def [](variable : Variable) : Float64
    recovering { optimize_objective }
    value_of(@vars[variable.object_id]?.try(&.symbol))
  end

  # Returns the value of *expression* under the solver's solution, without writing
  # into any variable.
  def [](expression : Expression) : Float64
    recovering { optimize_objective }
    expression.terms.sum(expression.constant) do |term|
      term.coefficient * value_of(@vars[term.variable.object_id]?.try(&.symbol))
    end
  end

  # Makes *variable* an edit variable with *strength*, so `#suggest` can steer it, and
  # returns *variable*.
  #
  # The edit holds *variable* at its current solved value until the first `#suggest`.
  # Raises `DuplicateEdit` if *variable* is already an edit variable and
  # `BadRequiredStrength` if *strength* is required.
  def add_edit(variable : Variable, strength : Strength | Strength::Preset = Strength::STRONG) : Variable
    strength = strength.strength if strength.is_a?(Strength::Preset)
    raise DuplicateEdit.new(variable) if @edits.has_key?(variable.object_id)
    raise BadRequiredStrength.new(variable) if strength.required?

    current = self[variable]
    constraint = Constraint.new(variable - current, :equal, strength)
    add(constraint)
    @edits[variable.object_id] = EditInfo.new(@cns[constraint], constraint, current)
    variable
  end

  # Makes *expression*, such as the right edge `left + width`, editable with
  # *strength*, and returns a new variable that stands for it: pass that variable to
  # `#suggest`, `#remove_edit` and `#has_edit?`.
  #
  # The variable equals *expression* through a required constraint, which
  # `#remove_edit` removes again; `#update` writes its value too. The edit holds
  # *expression* at its current solved value until the first `#suggest`. Raises
  # `BadRequiredStrength` if *strength* is required.
  #
  # ```
  # right = solver.add_edit(left + width)
  # solver.suggest(right, 300)
  # ```
  def add_edit(expression : Operand, strength : Strength | Strength::Preset = Strength::STRONG) : Variable
    strength = strength.strength if strength.is_a?(Strength::Preset)
    variable = Variable.new(expression.to_expression.to_s)
    raise BadRequiredStrength.new(variable) if strength.required?

    link = add(variable - expression == 0)
    add_edit(variable, strength)
    @edits.update(variable.object_id, &.with_link(link))
    variable
  end

  # Stops *variable* from being an edit variable.
  #
  # Raises `UnknownEdit` if *variable* is not an edit variable.
  def remove_edit(variable : Variable) : Nil
    info = edit_info(variable)
    remove(info.constraint)
    info.link.try { |link| remove(link) }
    @edits.delete(variable.object_id)
    shrink_scale if info.constant.abs >= @scale
  end

  # Returns whether *variable* is an edit variable.
  def has_edit?(variable : Variable) : Bool
    @edits.has_key?(variable.object_id)
  end

  # Makes *variable* an edit variable with *strength* for the duration of the block, and
  # yields an `Edit` that steers it.
  #
  # Raises like `#add_edit`. The edit variable is removed when the block returns or
  # raises.
  #
  # ```
  # solver.edit(width) do |edit|
  #   edit.suggest(250)
  #   solver.update
  # end
  # ```
  def edit(variable : Operand, strength : Strength | Strength::Preset = Strength::STRONG, & : Edit ->) : Nil
    edited = add_edit(variable, strength)
    begin
      yield Edit.new(self, edited)
    ensure
      remove_edit(edited) if has_edit?(edited)
    end
  end

  # Suggests *value* for the edit variable *variable*.
  #
  # Raises `UnknownEdit` if *variable* is not an edit variable and `ArgumentError` if
  # *value* is NaN or infinite.
  def suggest(variable : Variable, value : Number) : Nil
    edit_info(variable)
    check_finite(value)
    recovering do
      optimize_objective
      shift(variable, edit_info(variable), value.to_f64)
      restore_feasibility
    end
  end

  # Suggests a value for each edit variable in *values*, a collection of
  # `{variable, value}` pairs, at once.
  #
  # Raises `UnknownEdit` or `ArgumentError`, before changing anything, if a variable is
  # not an edit variable or a value is NaN or infinite.
  #
  # ```
  # solver.suggest([{width, 250}, {height, 100}])
  # ```
  def suggest(values : Enumerable({Variable, Number})) : Nil
    values.each do |variable, value|
      edit_info(variable)
      check_finite(value)
    end
    recovering do
      optimize_objective
      values.each { |variable, value| shift(variable, edit_info(variable), value.to_f64) }
      restore_feasibility
    end
  end

  # Writes the current solution into the value of every variable in the solver.
  def update : Nil
    update { }
  end

  # Writes the current solution into the value of every variable in the solver, and
  # yields each variable whose value changed.
  def update(& : Variable ->) : Nil
    recovering { optimize_objective }
    @vars.each_value do |info|
      value = value_of(info.symbol)
      variable = info.variable
      next if value == variable.value
      variable.value = value
      yield variable
    end
  end

  # Removes every constraint and edit variable.
  def reset : Nil
    @cns.clear
    @vars.clear
    @edits.clear
    clear_tableau
  end

  private def clear_tableau : Nil
    @symbols = [Sym::INVALID] of Sym
    @rows = [nil] of Row(Float64)?
    @columns = [nil] of SymSet?
    @markers = [nil] of Constraint?
    @free_ids.clear
    @infeasible.clear
    @objective = Row(Cost).new(Cost::ZERO)
    @artificial = nil
    @dirty = false
    @scale = 1.0
    @journaling = false
    @journal.clear
    @journaled = [false]
    @created.clear
  end

  # Runs the block; when rounding has corrupted the tableau, rebuilds it and runs the
  # block once more.
  private def recovering(& : -> T) : T forall T
    yield
  rescue Stall
    rebuild
    begin
      yield
    rescue Stall
      raise InternalError.new("Solver failed to converge")
    end
  end

  # Rebuilds the tableau from the constraints and edits, discarding accumulated rounding.
  #
  # Constraints are added again in their original order; each edit starts from the
  # constant of its edit constraint and is shifted to its last suggested value.
  private def rebuild : Nil
    constraints = @cns.keys
    edits = @edits.compact_map { |id, info| @vars[id]?.try { |var_info| {var_info.variable, info} } }
    @cns.clear
    @vars.clear
    @edits.clear
    clear_tableau
    constraints.each do |constraint|
      insert(constraint).try { raise InternalError.new("Solver failed to rebuild: #{constraint} conflicts") }
    end
    optimize_objective
    edits.each do |variable, info|
      tag = @cns[info.constraint]? || next
      fresh = EditInfo.new(tag, info.constraint, -info.constraint.expression.constant, info.link)
      @edits[variable.object_id] = fresh
      shift(variable, fresh, info.constant)
    end
    restore_feasibility
  rescue Stall
    raise InternalError.new("Solver failed to rebuild")
  end

  # Writes the solver's internal state to *io*, for debugging.
  #
  # The format is not stable.
  def dump(io : IO) : Nil
    io << "Objective\n  " << @objective << '\n'
    io << "Tableau\n"
    each_row { |basic, row| io << "  " << basic << " = " << row << '\n' }
    io << "Infeasible\n"
    @infeasible.each { |symbol| io << "  " << symbol << '\n' }
    io << "Variables\n"
    @vars.each_value do |info|
      io << "  " << info.variable.name << ": " << info.symbol << ", used by " << info.count << '\n'
    end
    io << "Edit variables\n"
    @edits.each { |id, info| io << "  " << @vars[id].variable.name << " = " << info.constant << '\n' }
    io << "Constraints\n"
    @cns.each { |constraint, tag| io << "  " << constraint << " | " << tag.marker << ' ' << tag.other << '\n' }
  end

  # :ditto:
  def dump : String
    String.build { |io| dump(io) }
  end

  private def check_finite(value : Number) : Nil
    raise ArgumentError.new("Suggested value must be finite: #{value}") unless value.to_f64.finite?
  end

  private def edit_info(variable : Variable) : EditInfo
    @edits[variable.object_id]? || raise UnknownEdit.new(variable)
  end

  # Moves the edit constant of *variable* to *value*, queueing rows that turn infeasible.
  private def shift(variable : Variable, info : EditInfo, value : Float64) : Nil
    grow_scale(value)
    delta = value - info.constant
    @edits[variable.object_id] = info.with_constant(value)
    marker = info.tag.marker
    other = info.tag.other

    if row = @rows[marker.id]
      @infeasible << marker if row.add(-delta) < 0.0
    elsif row = @rows[other.id]
      @infeasible << other if row.add(delta) < 0.0
    else
      each_basic_with(marker) do |basic|
        r = row_of(basic)
        @infeasible << basic if r.add(delta * r.coefficient_for(marker)) < 0.0 && !basic.external?
      end
    end
  end

  # Only edit constants changed, so a row the dual simplex cannot repair means rounding
  # has corrupted the tableau.
  private def restore_feasibility : Nil
    dual_optimize.try { raise Stall.new }
  end

  private def pivot_budget : Int32
    PIVOTS_PER_SYMBOL * @symbols.size + PIVOTS_FLOOR
  end

  private def optimize_objective : Nil
    return unless @dirty
    optimize(@objective)
    @dirty = false
  end

  # Returns a new symbol, reusing the id of a freed one if possible.
  private def new_symbol(kind : Sym::Kind) : Sym
    if id = @free_ids.pop?
      symbol = Sym.new(id, kind)
      @symbols[id] = symbol
    else
      id = @symbols.size.to_u32
      raise InternalError.new("Symbol ids exhausted") if id > Sym::MAX_ID
      symbol = Sym.new(id, kind)
      @symbols << symbol
      @rows << nil
      @columns << nil
      @markers << nil
      @journaled << false
    end
    @created << symbol if @journaling
    symbol
  end

  # Releases the id of *symbol*, which no row may hold.
  private def free_symbol(symbol : Sym) : Nil
    id = symbol.id
    @objective.remove(symbol)
    @symbols[id] = Sym::INVALID
    @markers[id] = nil
    @free_ids << id
  end

  # Removes *symbol* from the tableau and the objective, fixing it at zero, and frees it.
  private def drop_symbol(symbol : Sym) : Nil
    take_row?(symbol).try { |row| recycle(row) }
    remove_column(symbol)
    free_symbol(symbol)
  end

  private def var_symbol(variable : Variable) : Sym
    if info = @vars[variable.object_id]?
      info.symbol
    else
      symbol = new_symbol(:external)
      @vars[variable.object_id] = VarInfo.new(variable, symbol)
      symbol
    end
  end

  # Yields each variable of *constraint* that has a column in the tableau.
  private def each_variable(constraint : Constraint, & : Variable ->) : Nil
    constraint.expression.terms.each do |term|
      yield term.variable unless Row.near_zero?(term.coefficient / constraint.magnitude)
    end
  end

  private def retain(variable : Variable) : Nil
    @vars.update(variable.object_id) { |info| info.with_count(info.count + 1) }
  end

  # Forgets *variable* when no constraint uses it anymore. Its column should be empty
  # then; any rounding residue is cleared with it.
  private def release(variable : Variable) : Nil
    info = @vars[variable.object_id]
    if info.count > 1
      @vars[variable.object_id] = info.with_count(info.count - 1)
    else
      @vars.delete(variable.object_id)
      drop_symbol(info.symbol)
    end
  end

  private def row_of(basic : Sym) : Row(Float64)
    @rows[basic.id] || raise InternalError.new("Symbol #{basic} is not basic")
  end

  private def each_row(& : Sym, Row(Float64) ->) : Nil
    @rows.each_with_index { |row, id| yield @symbols[id], row if row }
  end

  # Stores *row* as the row of *basic* and indexes its symbols.
  private def put_row(basic : Sym, row : Row(Float64)) : Nil
    record(basic)
    @rows[basic.id] = row
    row.each_symbol { |symbol| column(symbol) << basic }
  end

  # Removes and returns the row of *basic*, if it is basic.
  private def take_row(basic : Sym) : Row(Float64)
    take_row?(basic) || raise InternalError.new("Symbol #{basic} is not basic")
  end

  private def take_row?(basic : Sym) : Row(Float64)?
    record(basic)
    row = @rows[basic.id] || return
    @rows[basic.id] = nil
    row.each_symbol { |symbol| unindex(symbol, basic) }
    row
  end

  # Makes *entering* basic in place of *leaving*.
  private def pivot(leaving : Sym, entering : Sym) : Nil
    row = take_row(leaving)
    row.solve_for(leaving, entering)
    substitute(entering, row)
    put_row(entering, row)
  end

  # Yields the basic symbol of every row that contains *symbol*.
  private def each_basic_with(symbol : Sym, & : Sym ->) : Nil
    @columns[symbol.id].try &.each { |basic| yield basic }
  end

  # Deletes the column of *symbol* from every row, fixing *symbol* at zero.
  private def remove_column(symbol : Sym) : Nil
    basics = @columns[symbol.id] || return
    basics.each do |basic|
      record(basic)
      row_of(basic).remove(symbol)
    end
    basics.clear
  end

  private def column(symbol : Sym) : SymSet
    @columns[symbol.id] ||= SymSet.new
  end

  private def unindex(symbol : Sym, basic : Sym) : Nil
    @columns[symbol.id].try &.delete(basic)
  end

  # Builds the tableau row for *constraint*, with every basic variable substituted out.
  private def create_row(constraint : Constraint) : {Tag, Row(Float64)}
    expression = constraint.expression
    strength = constraint.strength
    magnitude = constraint.magnitude
    row = spare_row
    row.clear(constraint.scaled_constant)

    expression.terms.each do |term|
      coefficient = term.coefficient / magnitude
      next if Row.near_zero?(coefficient)
      symbol = var_symbol(term.variable)
      if basic = @rows[symbol.id]
        row.insert(basic, coefficient)
      else
        row.insert(symbol, coefficient)
      end
    end

    tag = case constraint.operator
          in .less_equal?, .greater_equal?
            coefficient = constraint.operator.less_equal? ? 1.0 : -1.0
            slack = new_symbol(:slack)
            row.insert(slack, coefficient)
            if strength.required?
              Tag.new(slack)
            else
              error = new_symbol(:error)
              row.insert(error, -coefficient / magnitude)
              @objective.insert(error, strength.cost)
              Tag.new(slack, error)
            end
          in .equal?
            if strength.required?
              dummy = new_symbol(:dummy)
              row.insert(dummy, 1.0)
              Tag.new(dummy)
            else
              plus = new_symbol(:error)
              minus = new_symbol(:error)
              row.insert(plus, -1.0 / magnitude)
              row.insert(minus, 1.0 / magnitude)
              @objective.insert(plus, strength.cost)
              @objective.insert(minus, strength.cost)
              Tag.new(plus, minus)
            end
          end

    row.reverse_sign if row.constant < 0.0
    {tag, row}
  end

  # Picks the symbol to solve a new row for, or `Sym::INVALID` if there is none that
  # keeps the tableau feasible.
  private def choose_subject(row : Row(Float64), tag : Tag) : Sym
    row.each { |symbol, coefficient| return symbol if symbol.external? && pivotable?(coefficient, row) }
    {tag.marker, tag.other}.each do |symbol|
      next unless symbol.restricted?
      coefficient = row.coefficient_for(symbol)
      return symbol if coefficient < 0.0 && pivotable?(coefficient, row)
    end
    Sym::INVALID
  end

  # Returns whether *coefficient* is large enough against the rest of *row* to pivot on.
  private def pivotable?(coefficient : Float64, row : Row(Float64)) : Bool
    magnitude = coefficient.abs
    magnitude >= 1.0 || magnitude >= PIVOT_TOLERANCE * row.max_magnitude
  end

  # Substitutes out the symbols of *row* that became basic since it was built.
  private def resubstitute(row : Row(Float64)) : Nil
    while basic = row.find_symbol { |symbol| !@rows[symbol.id].nil? }
      row.substitute(basic, row_of(basic))
    end
    row.reverse_sign if row.constant < 0.0
  end

  # Adds the row of a required inequality whose slack *marker* would start out negative,
  # and restores feasibility with the dual simplex method. Returns the conflicting
  # constraints, after undoing the attempt, if the row cannot be satisfied.
  private def add_infeasible_row(row : Row(Float64), marker : Sym) : Array(Constraint)?
    if @dirty
      optimize_objective
      resubstitute(row)
    end
    begin_journal
    row.solve_for(marker)
    put_row(marker, row)
    @infeasible << marker
    if failed = dual_optimize
      conflicts = conflicts_in(row_of(failed), failed)
      rollback
      conflicts
    else
      commit
      nil
    end
  end

  # Adds *row* through an artificial variable. Returns the conflicting constraints,
  # after undoing the attempt, if the row cannot be satisfied.
  private def add_with_artificial_variable(row : Row(Float64)) : Array(Constraint)?
    begin_journal
    artificial_symbol = new_symbol(:slack)
    put_row(artificial_symbol, row)
    artificial = spare_row.copy_from(row)
    @artificial = artificial
    optimize(artificial)
    @artificial = nil

    if negligible?(artificial.constant) && pivot_out_artificial(artificial_symbol)
      commit
      drop_symbol(artificial_symbol)
      conflicts = nil
    else
      conflicts = conflicts_in(artificial)
      rollback
    end
    recycle(artificial)
    conflicts
  end

  # Makes *artificial_symbol* parametric so it can be dropped. Returns false if its row
  # has no restricted symbol to pivot in.
  private def pivot_out_artificial(artificial_symbol : Sym) : Bool
    basic = take_row?(artificial_symbol) || return true
    return true if basic.empty?
    entering = Sym::INVALID
    largest = 0.0
    basic.each do |symbol, coefficient|
      next unless symbol.restricted? && coefficient.abs > largest
      largest = coefficient.abs
      entering = symbol
    end
    return false if entering.invalid? || !pivotable?(largest, basic)
    basic.solve_for(artificial_symbol, entering)
    substitute(entering, basic)
    put_row(entering, basic)
    true
  end

  # Returns the required constraints whose markers appear in *row* or are *basic*.
  private def conflicts_in(row : Row(Float64), basic : Sym = Sym::INVALID) : Array(Constraint)
    conflicts = [] of Constraint
    collect = ->(symbol : Sym) do
      if (constraint = @markers[symbol.id]) && constraint.strength.required? && conflicts.none?(&.same?(constraint))
        conflicts << constraint
      end
    end
    collect.call(basic) unless basic.invalid?
    row.each_symbol { |symbol| collect.call(symbol) }
    conflicts
  end

  private def begin_journal : Nil
    @journaling = true
    @saved_objective.copy_from(@objective)
  end

  # Saves the row of *basic*, or its absence, the first time a journaled add changes it.
  private def record(basic : Sym) : Nil
    return unless @journaling
    id = basic.id
    return if @journaled[id]
    @journaled[id] = true
    @journal << {basic, @rows[id].try { |row| spare_row.copy_from(row) }}
  end

  # Keeps the changes and stops journaling.
  private def commit : Nil
    @journaling = false
    @journal.each do |basic, saved|
      @journaled[basic.id] = false
      saved.try { |row| recycle(row) }
    end
    @journal.clear
    @created.clear
  end

  # Restores every journaled row and the objective, frees the symbols created since the
  # journal began, and stops journaling.
  private def rollback : Nil
    @journaling = false
    @journal.each do |basic, saved|
      id = basic.id
      @journaled[id] = false
      current = @rows[id]
      if saved && current
        current.each_difference(saved) do |symbol, in_current|
          in_current ? unindex(symbol, basic) : column(symbol) << basic
        end
        @rows[id] = saved
        recycle(current)
      elsif saved
        put_row(basic, saved)
      elsif current
        take_row?(basic)
        recycle(current)
      end
    end
    @journal.clear
    @objective, @saved_objective = @saved_objective, @objective
    @infeasible.clear
    @created.each { |symbol| free_symbol(symbol) }
    @created.clear
  end

  # Adds *constraints* and then *constraint* to a scratch solver. Returns the conflicts it
  # reports, or nil when *constraint* fits.
  private def conflicts_with(constraints : Array(Constraint), constraint : Constraint) : Array(Constraint)?
    scratch = Solver.new
    constraints.each { |kept| scratch.add(kept) }
    scratch.add(constraint)
    nil
  rescue error : UnsatisfiableConstraint
    error.conflicts
  end

  # Recomputes the scale from the constants still in the solver, after the largest one
  # left.
  private def shrink_scale : Nil
    @scale = 1.0
    @cns.each_key { |constraint| grow_scale(constraint.scaled_constant) }
    @edits.each_value { |info| grow_scale(info.constant) }
  end

  private def value_of(symbol : Sym?) : Float64
    return 0.0 unless symbol
    (@rows[symbol.id].try(&.constant) || 0.0) + 0.0 # normalizes -0.0
  end

  private def grow_scale(constant : Float64) : Nil
    magnitude = constant.abs
    @scale = magnitude if magnitude > @scale
  end

  private def negligible?(constant : Float64) : Bool
    constant.abs < CONSTANT_EPSILON * @scale
  end

  private def spare_row : Row(Float64)
    @spare_rows.pop? || Row(Float64).new(0.0)
  end

  private def recycle(row : Row(Float64)) : Nil
    @spare_rows << row if @spare_rows.size < SPARE_ROWS
  end

  # Eliminates *marker* from the tableau, dropping the one row that defines it.
  # Returns false if no row holds *marker*.
  private def remove_symbol(marker : Sym) : Bool
    if row = take_row?(marker)
      recycle(row)
      return true
    end
    leaving = marker_leaving_symbol(marker)
    unless leaving
      # Every row holds *marker* with a coefficient that is rounding noise, so the
      # constraint no longer shapes the tableau.
      return false if column(marker).empty?
      remove_column(marker)
      return true
    end
    row = take_row(leaving)
    row.solve_for(leaving, marker)
    substitute(marker, row)
    recycle(row)
    true
  end

  # Replaces *symbol* with *row* everywhere in the tableau.
  private def substitute(symbol : Sym, row : Row(Float64)) : Nil
    if basics = @columns[symbol.id]
      basics.each do |basic|
        record(basic)
        r = row_of(basic)
        r.substitute(symbol, row) do |cell, entered|
          next if cell == symbol
          entered ? column(cell) << basic : unindex(cell, basic)
        end
        @infeasible << basic if !basic.external? && r.constant < 0.0 && !negligible?(r.constant)
      end
      basics.clear
    end
    @objective.substitute(symbol, row)
    @artificial.try(&.substitute(symbol, row))
  end

  # Minimizes *objective* with the primal simplex method.
  #
  # Among rows with the same ratio the lowest basic id leaves, so degenerate pivots do not
  # depend on hash order.
  private def optimize(objective : Row(T)) : Nil forall T
    budget = pivot_budget
    while entering = objective.entering_symbol
      raise Stall.new if (budget -= 1) < 0
      leaving = nil
      best = Float64::MAX
      each_basic_with(entering) do |basic|
        next if basic.external?
        row = row_of(basic)
        coefficient = row.coefficient_for(entering)
        next unless coefficient < 0.0
        ratio = -row.constant / coefficient
        if (ratio < best || (ratio == best && leaving && basic.id < leaving.id)) && pivotable?(coefficient, row)
          best = ratio
          leaving = basic
        end
      end

      if leaving
        pivot(leaving, entering)
      else
        # The objective is bounded below, so an unbounded direction can only come from
        # rounding. A negligible cost is dropped; anything larger means the tableau is
        # corrupted.
        unless Row.magnitude(objective.coefficient_for(entering)) < RESIDUE * Math.max(1.0, objective.max_magnitude)
          raise Stall.new
        end
        objective.remove(entering)
      end
    end
  end

  # Restores feasibility with the dual simplex method. Returns the basic symbol of a row
  # that cannot be made feasible, or nil on success.
  # Removes and returns the queued basic whose row has the most negative constant,
  # dropping queued rows that became feasible.
  private def most_infeasible : Sym?
    best = nil
    best_constant = 0.0
    i = 0
    while i < @infeasible.size
      basic = @infeasible.unsafe_fetch(i)
      row = @rows[basic.id]
      if row && row.constant < 0.0 && !negligible?(row.constant)
        if best.nil? || row.constant < best_constant
          best = i
          best_constant = row.constant
        end
        i += 1
      else
        @infeasible.swap(i, -1)
        @infeasible.pop
      end
    end
    return unless best
    @infeasible.swap(best, -1)
    @infeasible.pop
  end

  private def dual_optimize : Sym?
    budget = pivot_budget
    while leaving = most_infeasible
      raise Stall.new if (budget -= 1) < 0
      row = row_of(leaving)

      entering = Sym::INVALID
      best = Cost::ZERO
      row.each do |symbol, coefficient|
        next if coefficient <= 0.0 || symbol.dummy?
        ratio = @objective.coefficient_for(symbol) * (1.0 / coefficient)
        if (entering.invalid? || ratio < best) && pivotable?(coefficient, row)
          best = ratio
          entering = symbol
        end
      end

      if entering.invalid?
        @infeasible.clear
        return leaving
      end
      pivot(leaving, entering)
    end
    nil
  end

  # Removes the objective contribution of the error symbol *marker*.
  private def remove_marker_effects(marker : Sym, strength : Strength) : Nil
    if row = @rows[marker.id]
      @objective.insert(row, -strength.cost)
    else
      @objective.insert(marker, -strength.cost)
    end
  end

  # Picks the row to pivot *marker* into when removing it.
  #
  # A basic dummy belongs to a redundant required equality and must stay at zero, so its
  # row wins outright: its constant is zero, so the pivot moves no other value, and the
  # redundant equality takes over from the removed one.
  private def marker_leaving_symbol(marker : Sym) : Sym?
    first = second = third = nil
    ratio1 = ratio2 = Float64::MAX
    each_basic_with(marker) do |basic|
      row = row_of(basic)
      coefficient = row.coefficient_for(marker)
      if basic.dummy? || basic.external?
        next unless pivotable?(coefficient, row)
        return basic if basic.dummy?
        third ||= basic
      elsif coefficient < 0.0
        ratio = -row.constant / coefficient
        if ratio < ratio1 && pivotable?(coefficient, row)
          ratio1 = ratio
          first = basic
        end
      else
        ratio = row.constant / coefficient
        if ratio < ratio2 && pivotable?(coefficient, row)
          ratio2 = ratio
          second = basic
        end
      end
    end
    first || second || third
  end
end
