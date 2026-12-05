module
public import Lynx

public section

-- Match the visible saved pins in the empty and singleton MapSet cases.
attribute [cbv_eval] Lynx.Term.mapEntries_nil Lynx.Term.mapEntries_singleton
