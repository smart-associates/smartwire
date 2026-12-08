.. Modified by Smart Associates Limited, 2026: module paths and imports
   are smartwire_pyida (upstream: nzpyida).

.. highlight:: python

Shared functions and methods
****************************

Custom Exceptions
=================

.. currentmodule:: smartwire_pyida.exceptions

Error
-----
.. autoclass:: Error

IdaDataBaseError
----------------
.. autoclass:: IdaDataBaseError

IdaDataFrameError
-----------------
.. autoclass:: IdaDataFrameError

PrimaryKeyError
---------------
.. autoclass:: PrimaryKeyError

IdaKMeansError
--------------
.. autoclass:: IdaKMeansError

IdaAssociationRulesError
------------------------
.. autoclass:: IdaAssociationRulesError

IdaNaiveBayesError
------------------
.. autoclass:: IdaNaiveBayesError

User Interactions
=================

.. currentmodule:: smartwire_pyida.utils

Configuring the environment
---------------------------

.. autofunction:: set_verbose

.. autofunction:: set_autocommit

.. note::

   Smart Associates (#232): ``set_autocommit`` has no effect on an open or
   new ``IdaDataBase``. Each connection keeps the mode of its constructor
   argument ``autocommit=``. The call emits a ``DeprecationWarning`` and logs
   a WARNING. The driver does not read or write the environment variable
   ``AUTOCOMMIT``.

