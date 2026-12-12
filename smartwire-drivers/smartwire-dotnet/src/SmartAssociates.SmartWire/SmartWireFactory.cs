using System.Data.Common;

namespace SmartAssociates.SmartWire;

/// <summary>
/// #982: the ADO.NET provider factory, so that generic code
/// (DbProviderFactories, DbDataAdapter users, ORMs) can make the objects of
/// this driver. .NET has no machine.config: register the factory once, at
/// start, with <see cref="Register"/> (or
/// <c>DbProviderFactories.RegisterFactory(SmartWireFactory.InvariantName, SmartWireFactory.Instance)</c>),
/// then call <c>DbProviderFactories.GetFactory("SmartAssociates.SmartWire")</c>.
/// <c>DbProviderFactories.GetFactory(connection)</c> works with no registration.
/// There is no command builder: the row description of NPS names no base
/// table or key, so give the data adapter its own Insert, Update and Delete
/// commands.
/// </summary>
public sealed class SmartWireFactory : DbProviderFactory
{
    /// <summary>The invariant name of the provider.</summary>
    public const string InvariantName = "SmartAssociates.SmartWire";

    /// <summary>The one instance (the field that DbProviderFactories reads).</summary>
    public static readonly SmartWireFactory Instance = new();

    private SmartWireFactory() { }

    /// <summary>Register the factory under <see cref="InvariantName"/>.</summary>
    public static void Register() => DbProviderFactories.RegisterFactory(InvariantName, Instance);

    public override bool CanCreateBatch => true;
    public override bool CanCreateCommandBuilder => false;
    public override bool CanCreateDataAdapter => true;
    public override bool CanCreateDataSourceEnumerator => false;

    public override DbConnection CreateConnection() => new SmartWireConnection();
    public override DbCommand CreateCommand() => new SmartWireCommand();
    public override DbParameter CreateParameter() => new SmartWireParameter();
    /// <summary>A generic builder: its quoting rule (a value with ';' in
    /// double quotes, an inner quote doubled) is the rule of the driver's
    /// connection string parser.</summary>
    public override DbConnectionStringBuilder CreateConnectionStringBuilder() => new();
    public override DbDataAdapter CreateDataAdapter() => new SmartWireDataAdapter();
    public override DbBatch CreateBatch() => new SmartWireBatch();
    public override DbBatchCommand CreateBatchCommand() => new SmartWireBatchCommand();
}
