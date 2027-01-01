import ViinoviCore

extension FingerprintProfile.Format {
  var native: Fingerprinter.Format {
    switch self {
    case .fasta: .fasta
    case .json: .json
    case .fastq: .fastq
    case .csv: .csv
    case .tsv: .tsv
    case .jsonLines: .jsonLines
    case .toml: .toml
    case .bed: .bed
    case .gff3: .gff3
    case .gtf: .gtf
    case .vcf: .vcf
    case .bcf: .bcf
    case .npy: .npy
    case .npz: .npz
    case .yaml: .yaml
    case .xml: .xml
    case .graphML: .graphML
    case .newick: .newick
    case .matrixMarket: .matrixMarket
    case .sqlite: .sqlite
    case .tar: .tar
    case .zip: .zip
    case .arrow: .arrow
    case .parquet: .parquet
    case .hdf5: .hdf5
    case .netCDF: .netCDF
    case .sam: .sam
    case .bam: .bam
    case .cram: .cram
    case .genBank: .genBank
    case .embl: .embl
    }
  }
}

extension FingerprintProfile.Mode {
  var native: Fingerprinter.Mode {
    switch self {
    case .structural: .structural
    case .orderIndependent: .orderIndependent
    case .sequenceMultiset: .sequenceMultiset
    case .readMultiset: .readMultiset
    }
  }
}
