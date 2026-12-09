# Modified by Smart Associates (2026) from IBM/nzalchemy — see README-SMART.md
# for the list of changes. Original work Copyright (c) IBM; licensed under the
# Apache License 2.0 (see LICENSE).

"""Alembic support for the NPS dialect (#497).

Alembic looks up an impl by the dialect name ('nzdbapi'). Without one it
raised KeyError: 'nzdbapi' on first use. This module registers the impl
and the NPS forms of the column DDL. The package imports it only when
Alembic is installed.

NPS refuses ALTER TABLE ... ADD COLUMN inside a transaction block. Run
migrations on a connection with isolation_level="AUTOCOMMIT" (see
README-SMART.md).
"""
from alembic.ddl.base import ColumnType, DropColumn, alter_table, format_column_name, format_type
from alembic.ddl.impl import DefaultImpl
from sqlalchemy.ext.compiler import compiles


class NetezzaImpl(DefaultImpl):
    __dialect__ = "nzdbapi"
    # NPS cannot run ADD COLUMN in a transaction block, so a migration
    # cannot be one transaction.
    transactional_ddl = False

    def create_index(self, index, **kw):
        # NPS has no indexes ("CREATE INDEX not supported"). Say so before
        # the statement reaches the appliance.
        raise NotImplementedError(
            "NPS has no indexes; remove index %r from the migration" % index.name)

    def drop_index(self, index, **kw):
        raise NotImplementedError(
            "NPS has no indexes; remove index %r from the migration" % index.name)


@compiles(DropColumn, "nzdbapi")
def _drop_column(element, compiler, **kw):
    # NPS needs a drop behaviour. RESTRICT refuses the drop when a view
    # depends on the column, so no other object is lost.
    return "%s DROP COLUMN %s RESTRICT" % (
        alter_table(compiler, element.table_name, element.schema),
        format_column_name(compiler, element.column.name))


@compiles(ColumnType, "nzdbapi")
def _column_type(element, compiler, **kw):
    # NPS changes a column type with MODIFY COLUMN (name type). NPS allows
    # only a longer VARCHAR/NVARCHAR, and refuses other changes itself.
    return "%s MODIFY COLUMN (%s %s)" % (
        alter_table(compiler, element.table_name, element.schema),
        format_column_name(compiler, element.column_name),
        format_type(compiler, element.type_))
