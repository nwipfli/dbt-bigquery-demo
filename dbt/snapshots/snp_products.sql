{% snapshot snp_products %}

{{
    config(
        unique_key = 'product_id',
        strategy = 'timestamp',
        updated_at = '_ingested_at',
        tags = ['operations']
    )
}}

select
    product_id,
    product_name,
    category,
    price,
    cost,
    margin_percentage,
    _ingested_at
from {{ ref('stg_products') }}

{% endsnapshot %}
