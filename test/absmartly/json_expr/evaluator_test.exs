defmodule ABSmartly.JSONExpr.EvaluatorTest do
  use ExUnit.Case, async: true

  alias ABSmartly.JSONExpr.Evaluator

  describe "JS numeric conversion boundaries" do
    test "precision and whitespace match ECMAScript conversions" do
      assert Evaluator.string_convert(0.6235798317206265) == "0.623579831720626"
      assert Evaluator.compare("0.623579831720626", 0.6235798317206265) == 0

      for prefix <- ["\uFEFF", "\u00A0", "\u2028", "\u2029", "\t\n\r "] do
        assert Evaluator.number_convert(prefix <> "12") == 12.0
      end

      for prefix <- [<<5>>, "\u0085", "\u180E", "\u200B"] do
        assert Evaluator.number_convert(prefix <> "12") == nil
      end
    end

    test "number_convert follows parseFloat for exponent forms" do
      assert Evaluator.number_convert("1.e2") == 100.0
      assert Evaluator.number_convert(" 12abc") == 12.0
      assert Evaluator.number_convert("-.5e1") == -5.0
      assert Evaluator.number_convert("e5") == nil
      assert Evaluator.compare(1, "1.e2") == -1
    end

    test "string_convert follows toFixed for negative zero and large numbers" do
      assert Evaluator.string_convert(-0.0) == "0"
      assert Evaluator.string_convert(1.0e21) == "1e+21"
      assert Evaluator.compare("0", -0.0) == 0
      assert Evaluator.compare("1e+21", 1.0e21) == 0
    end
  end

  describe "evaluate/2" do
    test "returns nil for nil expression" do
      assert Evaluator.evaluate(nil, %{}) == nil
    end

    # JS jsonexpr/evaluator.ts:65-79 - a bare scalar (not array/object) evaluates to null
    test "returns nil for bare scalar expressions" do
      assert Evaluator.evaluate(42, %{}) == nil
      assert Evaluator.evaluate("hello", %{}) == nil
      assert Evaluator.evaluate(true, %{}) == nil
      assert Evaluator.evaluate(false, %{}) == nil
    end

    test "returns nil when no recognized operator" do
      assert Evaluator.evaluate(%{"unknown" => 42}, %{}) == nil
    end

    test "treats array as implicit AND" do
      assert Evaluator.evaluate([%{"value" => true}, %{"value" => true}], %{}) == true
      assert Evaluator.evaluate([%{"value" => true}, %{"value" => false}], %{}) == false
    end
  end

  describe "value operator" do
    test "returns the value" do
      assert Evaluator.evaluate(%{"value" => true}, %{}) == true
      assert Evaluator.evaluate(%{"value" => false}, %{}) == false
      assert Evaluator.evaluate(%{"value" => 42}, %{}) == 42
      assert Evaluator.evaluate(%{"value" => "hello"}, %{}) == "hello"
      assert Evaluator.evaluate(%{"value" => nil}, %{}) == nil
    end
  end

  describe "var operator" do
    test "extracts simple variables" do
      vars = %{"a" => 1, "b" => true, "c" => "hello"}
      assert Evaluator.evaluate(%{"var" => "a"}, vars) == 1
      assert Evaluator.evaluate(%{"var" => "b"}, vars) == true
      assert Evaluator.evaluate(%{"var" => "c"}, vars) == "hello"
    end

    test "extracts nested variables with path" do
      vars = %{"f" => %{"y" => %{"x" => 3}}}
      assert Evaluator.evaluate(%{"var" => "f/y/x"}, vars) == 3
      assert Evaluator.evaluate(%{"var" => "f/y"}, vars) == %{"x" => 3}
    end

    test "extracts array elements by index" do
      vars = %{"d" => [1, 2, 3]}
      assert Evaluator.evaluate(%{"var" => "d/0"}, vars) == 1
      assert Evaluator.evaluate(%{"var" => "d/1"}, vars) == 2
      assert Evaluator.evaluate(%{"var" => "d/2"}, vars) == 3
      assert Evaluator.evaluate(%{"var" => "d/3"}, vars) == nil
    end

    test "extracts nested array objects" do
      vars = %{"e" => [1, %{"z" => 2}, 3]}
      assert Evaluator.evaluate(%{"var" => "e/1/z"}, vars) == 2
    end

    test "returns nil for non-existent paths" do
      vars = %{"a" => 1}
      assert Evaluator.evaluate(%{"var" => "b"}, vars) == nil
      assert Evaluator.evaluate(%{"var" => "a/0"}, vars) == nil
    end

    test "returns nil for non-string var" do
      assert Evaluator.evaluate(%{"var" => 42}, %{}) == nil
    end
  end

  describe "and operator" do
    test "returns true when all expressions are truthy" do
      expr = %{"and" => [%{"value" => true}, %{"value" => 1}, %{"value" => "abc"}]}
      assert Evaluator.evaluate(expr, %{}) == true
    end

    test "returns false when any expression is falsy" do
      expr = %{"and" => [%{"value" => true}, %{"value" => false}, %{"value" => "abc"}]}
      assert Evaluator.evaluate(expr, %{}) == false
    end

    test "returns true for empty list" do
      assert Evaluator.evaluate(%{"and" => []}, %{}) == true
    end

    test "short-circuits on false" do
      expr = %{"and" => [%{"value" => false}, %{"value" => true}]}
      assert Evaluator.evaluate(expr, %{}) == false
    end

    # JS operators/and.ts:7-9 - null is booleanConverted to false
    test "returns false when encountering nil" do
      expr = %{"and" => [%{"value" => nil}]}
      assert Evaluator.evaluate(expr, %{}) == false
    end
  end

  describe "or operator" do
    test "returns true when any expression is truthy" do
      expr = %{"or" => [%{"value" => false}, %{"value" => true}]}
      assert Evaluator.evaluate(expr, %{}) == true
    end

    test "returns false when all expressions are falsy" do
      expr = %{"or" => [%{"value" => false}, %{"value" => 0}, %{"value" => ""}]}
      assert Evaluator.evaluate(expr, %{}) == false
    end

    # JS operators/or.ts:11 - returns args.length === 0
    test "returns true for empty list" do
      assert Evaluator.evaluate(%{"or" => []}, %{}) == true
    end

    test "short-circuits on true" do
      expr = %{"or" => [%{"value" => true}, %{"value" => false}]}
      assert Evaluator.evaluate(expr, %{}) == true
    end

    # JS operators/or.ts:7-11 - null is booleanConverted to false
    test "returns false when encountering nil" do
      expr = %{"or" => [%{"value" => nil}]}
      assert Evaluator.evaluate(expr, %{}) == false
    end
  end

  describe "not operator" do
    test "negates boolean" do
      assert Evaluator.evaluate(%{"not" => %{"value" => true}}, %{}) == false
      assert Evaluator.evaluate(%{"not" => %{"value" => false}}, %{}) == true
    end

    test "negates truthy values" do
      assert Evaluator.evaluate(%{"not" => %{"value" => 1}}, %{}) == false
      assert Evaluator.evaluate(%{"not" => %{"value" => 0}}, %{}) == true
      assert Evaluator.evaluate(%{"not" => %{"value" => "abc"}}, %{}) == false
      assert Evaluator.evaluate(%{"not" => %{"value" => ""}}, %{}) == true
    end

    # JS operators/not.ts:6 - !booleanConvert(null) == true
    test "returns true for nil" do
      assert Evaluator.evaluate(%{"not" => %{"value" => nil}}, %{}) == true
    end
  end

  describe "null operator" do
    test "returns true for nil" do
      assert Evaluator.evaluate(%{"null" => %{"value" => nil}}, %{}) == true
    end

    test "returns false for non-nil" do
      assert Evaluator.evaluate(%{"null" => %{"value" => 1}}, %{}) == false
      assert Evaluator.evaluate(%{"null" => %{"value" => ""}}, %{}) == false
      assert Evaluator.evaluate(%{"null" => %{"value" => false}}, %{}) == false
    end

    test "returns true for undefined variable" do
      assert Evaluator.evaluate(%{"null" => %{"var" => "missing"}}, %{}) == true
    end
  end

  describe "string lhs with integer rhs" do
    test "converts integer rhs like JS stringConvert instead of crashing" do
      assert Evaluator.compare("1", 1) == 0
      assert Evaluator.compare("abc", 1) == 1
      assert Evaluator.string_convert(1) == "1"

      assert Evaluator.evaluate(%{"eq" => [%{"var" => "count"}, %{"value" => 1}]}, %{
               "count" => "1"
             }) == true

      assert Evaluator.evaluate(%{"eq" => [%{"var" => "count"}, %{"value" => 1}]}, %{
               "count" => "abc"
             }) == false
    end
  end

  describe "eq operator" do
    test "compares equal values" do
      assert Evaluator.evaluate(%{"eq" => [%{"value" => 1}, %{"value" => 1}]}, %{}) == true

      assert Evaluator.evaluate(%{"eq" => [%{"value" => "abc"}, %{"value" => "abc"}]}, %{}) ==
               true

      assert Evaluator.evaluate(%{"eq" => [%{"value" => true}, %{"value" => true}]}, %{}) == true
      # A null operand short-circuits to nil (canonical: null == null is not a match).
      assert Evaluator.evaluate(%{"eq" => [%{"value" => nil}, %{"value" => nil}]}, %{}) == nil
    end

    test "compares unequal values" do
      assert Evaluator.evaluate(%{"eq" => [%{"value" => 1}, %{"value" => 2}]}, %{}) == false

      assert Evaluator.evaluate(%{"eq" => [%{"value" => "abc"}, %{"value" => "def"}]}, %{}) ==
               false

      assert Evaluator.evaluate(%{"eq" => [%{"value" => true}, %{"value" => false}]}, %{}) ==
               false
    end

    test "returns nil for incomparable / null types" do
      assert Evaluator.evaluate(%{"eq" => [%{"value" => 1}, %{"value" => nil}]}, %{}) == nil
      assert Evaluator.evaluate(%{"eq" => [%{"value" => nil}, %{"value" => 1}]}, %{}) == nil
    end
  end

  describe "gt operator" do
    test "compares greater values" do
      assert Evaluator.evaluate(%{"gt" => [%{"value" => 2}, %{"value" => 1}]}, %{}) == true
      assert Evaluator.evaluate(%{"gt" => [%{"value" => 1}, %{"value" => 2}]}, %{}) == false
      assert Evaluator.evaluate(%{"gt" => [%{"value" => 1}, %{"value" => 1}]}, %{}) == false
    end

    test "compares strings" do
      assert Evaluator.evaluate(%{"gt" => [%{"value" => "bcd"}, %{"value" => "abc"}]}, %{}) ==
               true

      assert Evaluator.evaluate(%{"gt" => [%{"value" => "abc"}, %{"value" => "bcd"}]}, %{}) ==
               false
    end
  end

  describe "gte operator" do
    test "compares greater or equal values" do
      assert Evaluator.evaluate(%{"gte" => [%{"value" => 2}, %{"value" => 1}]}, %{}) == true
      assert Evaluator.evaluate(%{"gte" => [%{"value" => 1}, %{"value" => 1}]}, %{}) == true
      assert Evaluator.evaluate(%{"gte" => [%{"value" => 1}, %{"value" => 2}]}, %{}) == false
    end
  end

  describe "lt operator" do
    test "compares less values" do
      assert Evaluator.evaluate(%{"lt" => [%{"value" => 1}, %{"value" => 2}]}, %{}) == true
      assert Evaluator.evaluate(%{"lt" => [%{"value" => 2}, %{"value" => 1}]}, %{}) == false
      assert Evaluator.evaluate(%{"lt" => [%{"value" => 1}, %{"value" => 1}]}, %{}) == false
    end
  end

  describe "lte operator" do
    test "compares less or equal values" do
      assert Evaluator.evaluate(%{"lte" => [%{"value" => 1}, %{"value" => 2}]}, %{}) == true
      assert Evaluator.evaluate(%{"lte" => [%{"value" => 1}, %{"value" => 1}]}, %{}) == true
      assert Evaluator.evaluate(%{"lte" => [%{"value" => 2}, %{"value" => 1}]}, %{}) == false
    end
  end

  describe "in operator" do
    # Operand order is haystack-first: [haystack, needle].
    test "checks string containment" do
      expr = %{"in" => [%{"value" => "abcd"}, %{"value" => "bc"}]}
      assert Evaluator.evaluate(expr, %{}) == true
    end

    test "checks string not contained" do
      expr = %{"in" => [%{"value" => "abcd"}, %{"value" => "xyz"}]}
      assert Evaluator.evaluate(expr, %{}) == false
    end

    test "checks array containment" do
      expr = %{"in" => [%{"value" => [1, 2, 3]}, %{"value" => 2}]}
      assert Evaluator.evaluate(expr, %{}) == true
    end

    test "checks array not contained" do
      expr = %{"in" => [%{"value" => [1, 2, 3]}, %{"value" => 4}]}
      assert Evaluator.evaluate(expr, %{}) == false
    end

    # JS operators/binary.ts:9-16 - null operand short-circuits to null
    test "returns nil for nil needle" do
      expr = %{"in" => [%{"value" => [1, 2]}, %{"value" => nil}]}
      assert Evaluator.evaluate(expr, %{}) == nil
    end

    # JS operators/binary.ts:9-16 - null operand short-circuits to null
    test "returns nil for nil haystack" do
      expr = %{"in" => [%{"value" => nil}, %{"value" => 1}]}
      assert Evaluator.evaluate(expr, %{}) == nil
    end

    # Every `in` case, [haystack, needle, expected], each also run through
    # `contains`, which must give the same result (the owner's cross-SDK
    # rule; JS operators/in.ts).
    @in_cases [
      # list haystack: an element that compares equal, converting the needle
      # to the element's type and comparing lists and maps by value (JS compare)
      {[1, 2, 3], 2, true},
      {[1, 2, 3], 4, false},
      {[1, 2, 3], 2.0, true},
      {[1, 2, 3], "2", true},
      {["1", "2"], 2, true},
      {["a", "b"], "b", true},
      {["a", "b"], "B", false},
      {["A", "B"], "b", false},
      {[true, false], true, true},
      {[true], false, false},
      {[true], 1, true},
      {[nil, 1], 1, true},
      {[[1], [2]], [2], true},
      {[%{"a" => 1}], %{"a" => 1}, true},
      {[], 1, false},
      # string haystack: a substring of the needle converted to a string
      {"abcd", "bc", true},
      {"abcd", "xyz", false},
      {"abcd", "BC", false},
      {"ABCD", "bc", false},
      {"abcd", "", true},
      {"", "", true},
      {"", "a", false},
      {"abc123", 123, true},
      {"abc123", 12.0, true},
      {"abc1.5", 1.5, true},
      {"is true", true, true},
      {"is false", false, true},
      {"naïve café", "é", true},
      {"abc", [1], false},
      {"abc", %{}, false},
      # map haystack: a key equal to the needle converted to a string
      {%{"a" => 1, "b" => 2}, "a", true},
      {%{"a" => 1}, "c", false},
      {%{"a" => 1}, "A", false},
      {%{"A" => 1}, "a", false},
      {%{"1" => true}, 1, true},
      {%{"true" => 1}, true, true},
      {%{}, "a", false},
      {%{"a" => 1}, [1], false},
      # no trimming and no Unicode normalisation: the needle is matched as is
      # (é below is NFC "\u00E9" against NFD "e\u0301")
      {%{"a" => 1}, " a", false},
      {"abcd", " bc", false},
      {["a", "b"], " a", false},
      {["\u00E9"], "e\u0301", false},
      {"cafe\u0301", "\u00E9", false},
      {%{"\u00E9" => 1}, "e\u0301", false},
      {["a", "b"], "a ", false},
      {"abcd", "bc ", false},
      {%{"a" => 1}, "a ", false},
      {[" a"], "a", false},
      {" abc", " a", true},
      {%{" a" => 1}, "a", false},
      {"a  b", "a b", false},
      {["e\u0301"], "\u00E9", false},
      {%{"e\u0301" => 1}, "\u00E9", false},
      {"caf\u00E9", "e\u0301", false},
      {"cafe\u0301", "e", true},
      # list haystack: each element is compared with the needle converted to
      # the element's type; an element is never searched as a substring
      {[1], "1abc", true},
      {[1], true, true},
      {[true], [1], true},
      {["abcd"], "bc", false},
      # map haystack: key presence, whatever the value; whole keys only; the
      # needle converted as JS stringConvert does
      {%{"a" => nil}, "a", true},
      {%{"a" => false}, "a", true},
      {%{"ab" => 1}, "a", false},
      {%{"ab" => 1}, "b", false},
      {%{"" => 1}, "", true},
      {%{"2" => 1}, 2.0, true},
      # any other haystack gives null
      {1, 1, nil},
      {12, 1, nil},
      {true, true, nil},
      {1.5, 1.5, nil},
      # a null operand gives null
      {nil, 1, nil},
      {[1, 2], nil, nil},
      {"abc", nil, nil},
      {%{"a" => 1}, nil, nil},
      {nil, nil, nil}
    ]

    test "contains gives the same result as in for every in case" do
      for {haystack, needle, expected} <- @in_cases,
          op <- ["in", "contains"] do
        expr = %{op => [%{"value" => haystack}, %{"value" => needle}]}

        assert Evaluator.evaluate(expr, %{}) == expected,
               "#{op}(#{inspect(haystack)}, #{inspect(needle)})"
      end
    end

    # The operand shape and evaluation order of a binary operator, the same
    # for contains as for in (JS operators/binary.ts): the first two
    # arguments are used, fewer than two (or a non-list) gives null, and the
    # needle is not evaluated when the haystack is null.
    test "contains takes its operands like in" do
      for op <- ["in", "contains"] do
        assert Evaluator.evaluate(
                 %{op => [%{"value" => "abc"}, %{"value" => "b"}, %{"value" => "z"}]},
                 %{}
               ) == true

        assert Evaluator.evaluate(%{op => [%{"value" => "abc"}]}, %{}) == nil
        assert Evaluator.evaluate(%{op => %{"value" => "abc"}}, %{}) == nil
        assert Evaluator.evaluate(%{op => []}, %{}) == nil

        # The unknown operator would log a warning if it were evaluated.
        evaluated =
          ExUnit.CaptureLog.capture_log([level: :warning], fn ->
            Evaluator.evaluate(%{"bogus" => 1}, %{})
          end)

        assert evaluated =~ "Unknown operator"

        log =
          ExUnit.CaptureLog.capture_log([level: :warning], fn ->
            assert Evaluator.evaluate(%{op => [%{"value" => nil}, %{"bogus" => 1}]}, %{}) == nil
          end)

        assert log == "", op
      end
    end

    test "contains reads its operands in the same order as in, from variables too" do
      vars = %{"tags" => ["beta", "pro"], "name" => "alpha-beta", "flags" => %{"beta" => true}}

      for haystack <- ["tags", "name", "flags"],
          needle <- ["beta", "gamma"] do
        args = [%{"var" => haystack}, %{"value" => needle}]
        swapped = [%{"value" => needle}, %{"var" => haystack}]

        assert Evaluator.evaluate(%{"contains" => args}, vars) ==
                 Evaluator.evaluate(%{"in" => args}, vars)

        assert Evaluator.evaluate(%{"contains" => swapped}, vars) ==
                 Evaluator.evaluate(%{"in" => swapped}, vars)
      end
    end
  end

  describe "match operator" do
    test "matches regex pattern" do
      expr = %{"match" => [%{"value" => "hello world"}, %{"value" => "hel.*rld"}]}
      assert Evaluator.evaluate(expr, %{}) == true
    end

    test "does not match non-matching pattern" do
      expr = %{"match" => [%{"value" => "hello world"}, %{"value" => "^xyz$"}]}
      assert Evaluator.evaluate(expr, %{}) == false
    end

    # JS operators/binary.ts:9-16 - null operand short-circuits to null
    test "returns nil for nil text" do
      expr = %{"match" => [%{"value" => nil}, %{"value" => "pattern"}]}
      assert Evaluator.evaluate(expr, %{}) == nil
    end

    # JS operators/binary.ts:9-16 - null operand short-circuits to null
    test "returns nil for nil pattern" do
      expr = %{"match" => [%{"value" => "text"}, %{"value" => nil}]}
      assert Evaluator.evaluate(expr, %{}) == nil
    end

    # JS operators/match.ts:13-14 - invalid regex gives null
    test "returns nil for invalid regex" do
      expr = %{"match" => [%{"value" => "text"}, %{"value" => "[invalid"}]}
      assert Evaluator.evaluate(expr, %{}) == nil
    end
  end

  describe "compare/2" do
    test "nil comparisons" do
      assert Evaluator.compare(nil, nil) == 0
      assert Evaluator.compare(nil, 0) == nil
      assert Evaluator.compare(nil, true) == nil
      assert Evaluator.compare(nil, "") == nil
      assert Evaluator.compare(0, nil) == nil
      assert Evaluator.compare(true, nil) == nil
      assert Evaluator.compare("", nil) == nil
    end

    test "boolean comparisons" do
      assert Evaluator.compare(true, true) == 0
      assert Evaluator.compare(false, false) == 0
      assert Evaluator.compare(true, false) == 1
      assert Evaluator.compare(false, true) == -1
    end

    test "number comparisons" do
      assert Evaluator.compare(0, 0) == 0
      assert Evaluator.compare(1, 1) == 0
      assert Evaluator.compare(2, 1) == 1
      assert Evaluator.compare(1, 2) == -1
      assert Evaluator.compare(1.5, 1) == 1
      assert Evaluator.compare(1, 1.5) == -1
    end

    test "string comparisons" do
      assert Evaluator.compare("", "") == 0
      assert Evaluator.compare("abc", "abc") == 0
      assert Evaluator.compare("bcd", "abc") == 1
      assert Evaluator.compare("abc", "bcd") == -1
    end

    # JS jsonexpr/evaluator.ts compare(): rhs is converted to lhs's type
    test "incomparable type pairs return nil" do
      assert Evaluator.compare(1, "abc") == nil
      assert Evaluator.compare([1], [2]) == nil
    end

    test "rhs is converted to the lhs type" do
      assert Evaluator.compare("abc", 1) == 1
      assert Evaluator.compare(true, "abc") == 0
      assert Evaluator.compare(1, true) == 0
    end
  end

  describe "complex audience expressions" do
    setup do
      john = %{"age" => 20, "language" => "en-US", "returning" => false}
      terry = %{"age" => 20, "language" => "en-GB", "returning" => true}
      kate = %{"age" => 50, "language" => "es-ES", "returning" => false}
      maria = %{"age" => 52, "language" => "pt-PT", "returning" => true}

      age_twenty_and_us = [
        %{"eq" => [%{"var" => "age"}, %{"value" => 20}]},
        %{"eq" => [%{"var" => "language"}, %{"value" => "en-US"}]}
      ]

      age_over_fifty = [%{"gte" => [%{"var" => "age"}, %{"value" => 50}]}]

      age_twenty_and_us_or_over_fifty = [
        %{"or" => [age_twenty_and_us, age_over_fifty]}
      ]

      returning = [%{"eq" => [%{"var" => "returning"}, %{"value" => true}]}]

      returning_and_age_twenty_and_us_or_over_fifty =
        [
          returning,
          age_twenty_and_us_or_over_fifty
        ]
        |> List.flatten()

      not_returning_and_spanish = [
        %{"not" => returning},
        %{"eq" => [%{"var" => "language"}, %{"value" => "es-ES"}]}
      ]

      %{
        john: john,
        terry: terry,
        kate: kate,
        maria: maria,
        age_twenty_and_us: age_twenty_and_us,
        age_over_fifty: age_over_fifty,
        age_twenty_and_us_or_over_fifty: age_twenty_and_us_or_over_fifty,
        returning: returning,
        returning_and_combo: returning_and_age_twenty_and_us_or_over_fifty,
        not_returning_and_spanish: not_returning_and_spanish
      }
    end

    test "AgeTwentyAndUS", %{
      john: john,
      terry: terry,
      kate: kate,
      maria: maria,
      age_twenty_and_us: expr
    } do
      assert evaluate_boolean(expr, john) == true
      assert evaluate_boolean(expr, terry) == false
      assert evaluate_boolean(expr, kate) == false
      assert evaluate_boolean(expr, maria) == false
    end

    test "AgeOverFifty", %{
      john: john,
      terry: terry,
      kate: kate,
      maria: maria,
      age_over_fifty: expr
    } do
      assert evaluate_boolean(expr, john) == false
      assert evaluate_boolean(expr, terry) == false
      assert evaluate_boolean(expr, kate) == true
      assert evaluate_boolean(expr, maria) == true
    end

    test "AgeTwentyAndUS_Or_AgeOverFifty", %{
      john: john,
      terry: terry,
      kate: kate,
      maria: maria,
      age_twenty_and_us_or_over_fifty: expr
    } do
      assert evaluate_boolean(expr, john) == true
      assert evaluate_boolean(expr, terry) == false
      assert evaluate_boolean(expr, kate) == true
      assert evaluate_boolean(expr, maria) == true
    end

    test "Returning", %{john: john, terry: terry, kate: kate, maria: maria, returning: expr} do
      assert evaluate_boolean(expr, john) == false
      assert evaluate_boolean(expr, terry) == true
      assert evaluate_boolean(expr, kate) == false
      assert evaluate_boolean(expr, maria) == true
    end

    test "Returning_And_AgeTwentyAndUS_Or_AgeOverFifty", %{
      john: john,
      terry: terry,
      kate: kate,
      maria: maria,
      returning_and_combo: expr
    } do
      assert evaluate_boolean(expr, john) == false
      assert evaluate_boolean(expr, terry) == false
      assert evaluate_boolean(expr, kate) == false
      assert evaluate_boolean(expr, maria) == true
    end

    test "NotReturning_And_Spanish", %{
      john: john,
      terry: terry,
      kate: kate,
      maria: maria,
      not_returning_and_spanish: expr
    } do
      assert evaluate_boolean(expr, john) == false
      assert evaluate_boolean(expr, terry) == false
      assert evaluate_boolean(expr, kate) == true
      assert evaluate_boolean(expr, maria) == false
    end
  end

  defp evaluate_boolean(exprs, vars) when is_list(exprs) do
    result = Evaluator.evaluate(%{"and" => exprs}, vars)
    result == true
  end
end
