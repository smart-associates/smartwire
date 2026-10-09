# Modified by Smart Associates Limited, 2026: the package is smartwire_pyida
# (upstream: nzpyida).
from smartwire_pyida import IdaDataBase, IdaDataFrame

from smartwire_pyida.ae.install import NZInstall

idadb = IdaDataBase('fyre', 'admin', 'password')

nzinstall = NZInstall(idadb, package_name='scikit-learn')
print(nzinstall.getResultCode())

