using System.Data.Common;

namespace SmartAssociates.SmartWire;

/// <summary>
/// #982: a data adapter. Fill reads with the SelectCommand. Update runs the
/// InsertCommand, UpdateCommand and DeleteCommand once per changed row; a
/// parameter takes its value from the row column that its SourceColumn
/// names (SourceVersion Original for the key of an UPDATE or DELETE). A
/// command that changes no row gives DBConcurrencyException, as in every
/// ADO.NET provider. The driver has no command builder (see
/// <see cref="SmartWireFactory"/>).
/// </summary>
public sealed class SmartWireDataAdapter : DbDataAdapter
{
    public SmartWireDataAdapter() { }
    public SmartWireDataAdapter(SmartWireCommand selectCommand) => SelectCommand = selectCommand;
    public SmartWireDataAdapter(string selectCommandText, SmartWireConnection connection)
        => SelectCommand = new SmartWireCommand(selectCommandText, connection);

    public new SmartWireCommand? SelectCommand
    {
        get => (SmartWireCommand?)base.SelectCommand;
        set => base.SelectCommand = value;
    }
    public new SmartWireCommand? InsertCommand
    {
        get => (SmartWireCommand?)base.InsertCommand;
        set => base.InsertCommand = value;
    }
    public new SmartWireCommand? UpdateCommand
    {
        get => (SmartWireCommand?)base.UpdateCommand;
        set => base.UpdateCommand = value;
    }
    public new SmartWireCommand? DeleteCommand
    {
        get => (SmartWireCommand?)base.DeleteCommand;
        set => base.DeleteCommand = value;
    }
}
