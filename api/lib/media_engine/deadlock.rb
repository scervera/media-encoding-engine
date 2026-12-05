module MediaEngine
  # Runs a transaction again when Postgres ended it to break a deadlock. Nothing of it
  # was kept, so running it again is safe.
  module Deadlock
    module_function

    def retrying(attempts: 3)
      yield
    rescue ActiveRecord::Deadlocked
      (attempts -= 1).positive? ? retry : raise
    end
  end
end
