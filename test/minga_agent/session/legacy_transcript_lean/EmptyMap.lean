module
public import Lynx

public section

-- A legacy snapshot with no saved pins enumerates an empty MapSet.
attribute [cbv_eval] Lynx.Term.mapEntries_nil
